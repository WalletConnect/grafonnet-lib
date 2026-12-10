/**
 * SLO burn-rate alert rules — the Grafana wrapper around slo/burn_rate.libsonnet.
 *
 * Grafana Unified Alerting (v10.4+).
 *
 * Produces ONE rule group per burn tier, each holding a single multi-dimensional rule
 * that unions every SLI opted into that tier. The tier owns its group name and its
 * evaluation interval; the mechanics, the tier table and the noise floor live in
 * burn_rate.libsonnet, and the indicators live in the consumer's own SLI table.
 *
 * Everything repo-specific is an `opts` field, because the two production consumers of
 * this file differed in exactly two things when it was extracted — the name of the label
 * carrying the priority, and the annotation's dimension and dashboard text. Those are
 * parameters; the rest is shared.
 *
 * The description reads, for a per-chain latency SLI:
 *
 *   2.1 days until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)
 *
 *   SLI: 89.2% < 500ms
 *   SLO: 95% < 500ms
 *
 *   Dashboard: SLIs row at 3d, then that chain's row under Chain RPC Router.
 *
 * USAGE
 *
 *   local sloRule = import 'grafonnet-lib/slo/rule.libsonnet';
 *   local slis    = import 'slis.libsonnet';
 *
 *   sloRule.ruleGroups(ds, folder_uid, slis, {
 *     name_prefix:    vars.envCapitalized,
 *     labels:         vars.labels,
 *     priority_label: 'og_priority',
 *     dimension_template: '{{ if $labels.chain_id }} on chain {{ $labels.chain_id }}{{ end }}',
 *     dashboard_hint: "then that chain's row under Chain RPC Router.",
 *   })
 *
 * The result is a list of rule groups, so a consumer aggregating groups from several
 * domains concatenates rather than appends:
 *
 *   rule_groups: [ appAlerts.ruleGroup(...), ... ] + sloRule.ruleGroups(...)
 *
 * Each group name must also appear wherever the consumer enumerates rule groups for
 * Terraform (they become `for_each` keys, so they cannot be derived from the render), or
 * the group is silently never provisioned.
 */
local alertRule = import '../alert_rule.libsonnet';
local instantQuery = import '../instant_query.libsonnet';
local defaultBurnRate = import 'burn_rate.libsonnet';

{
  /**
   * @param ds          object with a `prometheus_uid` field
   * @param folder_uid  Grafana folder to create the groups in
   * @param slis        list of SLIs (see the contract at the top of burn_rate.libsonnet)
   * @param opts        see `defaults` below
   */
  ruleGroups(ds, folder_uid, slis, opts = {})::
    local o = $.defaults + opts;
    local burnRate = o.burn_rate;

    // Group names must be unique or two tiers would write to the same Grafana group and
    // the later one would silently replace the earlier. jsonnet is lazy, so this has to
    // sit somewhere that is always evaluated — the comprehension below references it.
    local uniqueGroups =
      local names = [t.group for t in burnRate.tiers];
      assert std.length(std.set(names)) == std.length(names) :
             'slo/rule.libsonnet: burn-rate tiers must have distinct `group` names, got %s' % [names];
      true;

    assert uniqueGroups;
    [
      alertRule.ruleGroup(
        name = t.group,
        folder_uid = folder_uid,
        interval_seconds = t.interval_seconds,
        rules = [$.rule(ds, folder_uid, slis, t, o)],
      )
      for t in burnRate.tiers
    ],

  /** One tier's rule. Exposed for consumers that assemble groups themselves. */
  rule(ds, folder_uid, slis, tier, opts = {})::
    local o = $.defaults + opts;
    local burnRate = o.burn_rate;
    // The percent of the 30-day budget spent inside the long window — see
    // burnRate.condition — as a NUMBER, for the annotations below.
    //
    // It has to come from `$values`, never from `$value`. In Grafana alerting `$value`
    // is a STRING: the human-readable rendering of every captured value, e.g.
    // `[ var='B' labels={sli="..."} value=12.3 ]`. Applying a float verb to it yields
    // `%!f(string=...)` on a real firing, and `%!f(string=)` when nothing was captured
    // at all — which is what the notification shows in place of the number.
    // `$values.<refId>.Value` is the float64. `B` is the reduce node that
    // alert_rule.libsonnet builds between the query (`A`) and the threshold (`C`), so
    // it is the one carrying the expression's value.
    //
    // Guarded with `with`, because `$values` is empty whenever the rule captured
    // nothing (NoData, or an evaluation error) and a bare `.Value` would render the
    // same class of garbage this replaces.
    //
    // Interpolated into the annotation formats as `%(pct)s`: jsonnet's `%` substitutes
    // values without rescanning them, so the `%.1f` inside needs no escaping.
    local budgetPct = '{{ with $values.B }}{{ printf "%.1f" .Value }}{{ else }}?{{ end }}';
    // How long a full 30-day budget lasts at the burn the alert actually SAW, as
    // opposed to the tier's threshold — a slow-burn tier fires at 1x but may really be
    // burning at 3x. Grafana annotation templates cannot do arithmetic, so this is a
    // server-side math expression over `B` (see `lastsNode`), read back through
    // `$values` exactly like `budgetPct`.
    local lasts = '{{ with $values.%s }}{{ printf "%%.1f" .Value }}{{ else }}?{{ end }}' % $.lastsRef;
    // The rule unions every SLI in the tier, so anything that differs per SLI (its name,
    // objective, threshold, how many decimals its percentages need) is chosen inside the
    // template by the instance's `sli` label.
    local covered = [s for s in slis if burnRate.covers(s, tier)];
    local perSli(f) =
      if std.length(covered) == 1 then f(covered[0])
      else std.join('', [
        '{{ %s eq $labels.sli "%s" }}%s' % [if i == 0 then 'if' else 'else if', covered[i].key, f(covered[i])]
        for i in std.range(0, std.length(covered) - 1)
      ]) + '{{ end }}';
    local threshold(s) = if std.objectHas(s, 'threshold') then ' ' + s.threshold else '';
    local sliLine(s) =
      '{{ with $values.%s }}{{ printf "%%.%df" .Value }}{{ else }}?{{ end }}%%%s' % [
        $.sliRef,
        $.objectiveDecimals(s) + 1,
        threshold(s),
      ];
    local sloLine(s) = '%s%%%s' % [$.objectivePct(s), threshold(s)];
    // Instant, not range: the burn windows live inside the expression, so evaluating it
    // once per rule run is all the `Last` reducer can use. See instant_query.
    local built = instantQuery(alertRule.prometheus(
      name = '%s - SLO %s' % [o.name_prefix, tier.name],
      folder_uid = folder_uid,
      rule_group = tier.group,
      datasource_uid = ds.prometheus_uid,
      expr = burnRate.expr(slis, tier),
      // The threshold is inside the expr (a series exists only while breaching), so the
      // rule only has to notice that a series appeared. The query is instant, so `Last`
      // reduces a single sample per series.
      condition = alertRule.reducers.Last,
      threshold = 0,
      op = alertRule.operators.GreaterThan,
      // One evaluation interval — see the `for_duration` note on burnRate.tiers.
      for_duration = tier.for_duration,
      labels = o.labels + {
        [o.priority_label]: tier.priority,
        // Ride into the notification so an alert can be read without opening Grafana,
        // and so routing can tell the tiers apart without parsing the rule name.
        burn_rate: '%g' % tier.burn,
        long_window: tier.long,
      },
      annotations = {
        // WHAT and WHERE first, in both fields. A notification is usually read as a
        // one-line title on a phone, so the burning dimension has to survive
        // truncation — `dimension_template` puts it immediately after the SLI name
        // rather than in a sentence two thirds of the way down.
        // Shaped to stand alone as a NOTIFICATION TITLE, which is why it repeats the
        // tier name already in the rule name: a contact point templated on
        // `.CommonAnnotations.summary` renders this and nothing else, so it has to carry
        // tier, indicator and dimension by itself. Numbers come last — they are the part
        // a truncated title can afford to lose.
        summary: '%(prefix)s - SLO %(tier)s: {{ $labels.sli }}%(dim)s — %(pct)s%% of 30-day budget in %(long)s (limit %(long_pct)s%%)' % {
          prefix: o.name_prefix,
          tier: tier.name,
          dim: o.dimension_template,
          pct: budgetPct,
          long: tier.long,
          long_pct: burnRate.budget_pct(tier, tier.long_seconds),
        },
        // Short lines, not prose: when the budget runs out, what is burning, then the
        // measured SLI against its objective. Real newlines, which Grafana and incident.io
        // both keep in a plain-text description.
        description: std.join('\n', [
          '%s days until SLO violation: %s%s' % [lasts, perSli($.sliName), o.dimension_template],
          '',
          'SLI: ' + perSli(sliLine),
          'SLO: ' + perSli(sloLine),
        ] + (
          if o.dashboard_hint == '' then []
          else ['', 'Dashboard: SLIs row at %s, %s' % [tier.long, o.dashboard_hint]]
        )),
      },
      no_data_state = alertRule.noDataStates.OK,
      // A burn-rate rule measures a 30-day budget; a datasource that errored for one
      // evaluation is not evidence about that budget. Left at the library default
      // (`Error`), Grafana raises a `DatasourceError` alert carrying THIS rule's
      // annotations, so a transient query failure pages the service's on-call with a
      // budget message whose every templated field is empty.
      //
      // The cost of `OK` is that a PERSISTENTLY broken rule goes quiet instead of
      // shouting. That is the right trade here only because rule health is a different
      // signal with a different audience: cover it with an alert on
      // `grafana_alerting_rule_evaluation_failures_total`, which reaches whoever owns
      // the monitoring stack rather than whoever is on call for the service.
      exec_err_state = alertRule.execErrStates.OK,
    ));
    built { data+: [$.lastsNode(tier)] + $.measuredNodes(ds, burnRate, covered, tier) },

  /** refId of the math node holding how many days a full 30-day budget lasts at the observed burn. */
  lastsRef:: 'LASTS',
  /** refId of the query holding the measured SLI, and of the reduce node over it. */
  sliQueryRef:: 'SLIQ',
  sliRef:: 'SLI',

  /**
   * A Grafana math expression over `B` (percent of the 30-day budget spent in the long
   * window): how many days a full budget lasts at the burn observed in that window.
   *
   *   pace  = B / (percent spent in the long window at exactly 1x)
   *   LASTS = 30 / pace, folded into one constant so it is a single division
   *
   * It does not feed the condition, which stays `C`. B is above the tier's threshold
   * whenever a series exists, so it never divides by 0.
   */
  lastsNode(tier)::
    local onePacePct = 100 * tier.long_seconds / (30 * 86400);
    {
      refId: $.lastsRef,
      queryType: '',
      relativeTimeRange: { from: 0, to: 0 },
      datasourceUid: '__expr__',
      model: {
        refId: $.lastsRef,
        type: 'math',
        datasource: { type: '__expr__', uid: '__expr__' },
        expression: '%.10g / $B' % (30 * onePacePct),
      },
    },

  /**
   * The measured SLI over the tier's long window (burn_rate.measured_pct), for the
   * annotation only: an instant query and a `Last` reduce, since Grafana only captures
   * single-number frames into `$values`.
   *
   * Safe to add beside the condition. Grafana turns the whole evaluation into NoData
   * when ANY query returns nothing, but this one has a series for every dimension with
   * bad events in the long window, which is every dimension that can fire.
   */
  measuredNodes(ds, burnRate, slis, tier):: [
    {
      refId: $.sliQueryRef,
      queryType: '',
      relativeTimeRange: { from: tier.interval_seconds, to: 0 },
      datasourceUid: ds.prometheus_uid,
      model: {
        refId: $.sliQueryRef,
        expr: std.join('\n  or\n', [burnRate.measured_pct(s, tier.long) for s in slis]),
        instant: true,
        range: false,
        interval: '',
        legendFormat: '',
      },
    },
    {
      refId: $.sliRef,
      queryType: '',
      relativeTimeRange: { from: 0, to: 0 },
      datasourceUid: '__expr__',
      model: {
        refId: $.sliRef,
        type: 'reduce',
        reducer: 'last',
        expression: $.sliQueryRef,
        datasource: { type: '__expr__', uid: '__expr__' },
      },
    },
  ],

  /** The SLI's readable name: its `name`, else its key in title case. */
  sliName(sli)::
    local acronyms = ['api', 'aws', 'evm', 'http', 'rpc', 'sdk', 'sli', 'slo', 'ui'];
    local word(w) = if std.member(acronyms, w) then std.asciiUpper(w) else std.asciiUpper(w[0]) + w[1:];
    if std.objectHas(sli, 'name') then sli.name
    else std.join(' ', [word(w) for w in std.split(sli.key, '-') if w != '']),

  /** The objective as a percentage, without float noise: 0.999 is "99.9". */
  objectivePct(sli):: '%g' % (100 * sli.objective),

  /** Decimal places in `objectivePct`; the measured SLI is printed with one more. */
  objectiveDecimals(sli)::
    local parts = std.split($.objectivePct(sli), '.');
    if std.length(parts) == 1 then 0 else std.length(parts[1]),

  defaults:: {
    /** Environment prefix on the rule name, e.g. 'Prod'. */
    name_prefix: '',
    /** Base labels merged onto every rule (environment, team, service, ...). */
    labels: {},
    /**
     * Which label carries the tier's priority. Grafana has no opinion; the routing
     * integration does, and the two repos this was extracted from disagreed
     * (`priority` vs `og_priority`), which is why this is a parameter and not a
     * constant.
     */
    priority_label: 'priority',
    /**
     * Names the burning dimension INLINE, right after the SLI, in both the summary and
     * the description. Go template, evaluated by Grafana against the alert instance, so
     * it must be guarded for SLIs that do not carry the label:
     *
     *     dimension_template: '{{ if $labels.chain_id }} on chain {{ $labels.chain_id }}{{ end }}'
     *
     * This exists because prose could not do the job. The previous version said "any
     * chain_id label on this instance names the chain that is burning" — which is a
     * description of where to find the answer rather than the answer, buried mid
     * paragraph, in an alert whose whole purpose is to say WHICH of sixty-nine chains
     * is burning. A notification is read as a one-line title first; the dimension has
     * to be in that line.
     *
     * Leading space is the caller's, since only they know whether the text reads as a
     * clause or a suffix.
     */
    dimension_template: '',
    /**
     * No longer rendered: the description is now a few short lines, and naming the
     * dimension is `dimension_template`'s job. Kept so existing callers still evaluate.
     */
    dimension_hint: '',
    /**
     * How the description's last line, "Dashboard: SLIs row at <window>, ...", ends.
     * Empty drops the line.
     */
    dashboard_hint: 'then the per-dimension panel for that indicator.',
    /**
     * The burn_rate module. Overridable so a consumer can retune the tier table
     * (`defaultBurnRate + { tiers:: [...] }`) without forking this file, and so the
     * tests can inject fixtures.
     */
    burn_rate: defaultBurnRate,
  },
}
