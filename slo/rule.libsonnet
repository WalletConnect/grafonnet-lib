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
 *   SLI: 95.42% < 500ms
 *   SLO: 95% < 500ms
 *
 *   Dashboard: https://<grafana>/d/<uid>?from=now-3d&to=now
 *
 * The SLI is over the trailing 30 days. Below the objective, the first line reads
 * "SLO is being violated: RPC Chain Latency on …"; under a day, the time is in hours or
 * minutes.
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
 *     dashboard_uid:  'blockchainapi-' + vars.environment,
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
    // Guarded, because a refId that captured nothing (NoData, an evaluation error, or
    // no series for this instance) is absent from `$values`. Not with `with`: `$values`
    // maps to a STRUCT, so a missing key yields the zero struct, which `with` treats as
    // present and prints as 0. A real capture of these rules always carries labels (at
    // least `sli`), so `.Labels` is the test. See `captured`.
    local budgetPct = $.captured('B', '{{ printf "%.1f" .Value }}', '?');
    // The description reads how long until the SLO is violated from the `LASTS` node
    // (see `lastsNodes`), and the 30-day SLI from its own query (see `annotation`).
    local covered = [s for s in slis if burnRate.covers(s, tier)];
    local annotation = $.annotation(ds, covered, o, tier.long, tier.interval_seconds, $.lastsRef);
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
        // Short lines, not prose: when the SLO will be violated (or that it is), what is
        // burning, then the 30-day SLI against its objective. Real newlines, which
        // Grafana and incident.io both keep in a plain-text description.
        description: annotation.description,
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
    built { data+: $.lastsNodes(ds, o, covered, tier) + annotation.data },

  /**
   * The description, and the nodes it reads besides `days_ref`, for any SLO rule over
   * `slis`. Public so a consumer's own SLO rule (a budget-aware "runway" rule, say) gets
   * the same text as the burn tiers: merge it in with
   *
   *   local a = sloRule.annotation(ds, slis, opts, '6h', 300, 'DAYS');
   *   rule { annotations+: { description: a.description }, data+: a.data }
   *
   * where `DAYS` is the rule's own node holding days until the SLO is violated (0 or
   * less once it is). `window` is the dashboard link's time range; `interval_seconds`
   * the rule's evaluation interval. `opts` are the same as `ruleGroups`'.
   */
  annotation(ds, slis, opts, window, interval_seconds, days_ref)::
    local o = $.defaults + opts;
    // The rule unions every SLI, so anything that differs per SLI (its name, objective,
    // threshold, how many decimals its percentages need) is chosen inside the template
    // by the instance's `sli` label.
    local perSli(f) =
      if std.length(slis) == 1 then f(slis[0])
      else std.join('', [
        '{{ %s eq $labels.sli "%s" }}%s' % [if i == 0 then 'if' else 'else if', slis[i].key, f(slis[i])]
        for i in std.range(0, std.length(slis) - 1)
      ]) + '{{ end }}';
    local threshold(s) = if std.objectHas(s, 'threshold') then ' ' + s.threshold else '';
    local sliLine(s) =
      // Two decimals finer than the objective, so a value just under it never rounds
      // up to read as meeting it.
      $.captured($.sliRef, '{{ printf "%%.%df" .Value }}' % ($.objectiveDecimals(s) + 2), '?') +
      '%' + threshold(s);
    local sloLine(s) = '%s%%%s' % [$.objectivePct(s), threshold(s)];
    {
      // Short lines, not prose: when the SLO will be violated (or that it is), what is
      // burning, then the 30-day SLI against its objective. Real newlines, which
      // Grafana and incident.io both keep in a plain-text description.
      description: std.join('\n', [
        // Below its objective over the trailing 30 days, the SLO is being violated
        // whatever the burn says, so that comes first.
        '{{ $objective := 0.0 }}%(setObjective)s{{ $violated := false }}' % { setObjective: perSli(function(s) '{{ $objective = %s }}' % $.objectiveFloat(s)) } +
        $.captured($.sliRef, '{{ if lt .Value $objective }}{{ $violated = true }}{{ end }}', '') +
        '{{ if $violated }}SLO is being violated{{ else }}%s{{ end }}: %s%s' % [$.untilViolation(days_ref), perSli($.sliName), o.dimension_template],
        '',
        'SLI: ' + perSli(sliLine),
        'SLO: ' + perSli(sloLine),
      ] + (
        if o.dashboard_uid == '' then []
        else ['', 'Dashboard: ' + $.dashboardUrl(o, window, perSli)]
      )),
      data: $.unitNodes(days_ref) + $.measuredNodes(ds, o.burn_rate, slis, interval_seconds),
    },

  /** refId of the node holding how many days are left until the SLO is violated. */
  lastsRef:: 'LASTS',
  /** The same in hours and in minutes, for the annotation's choice of unit. */
  lastsHoursRef:: 'LASTS_H',
  lastsMinutesRef:: 'LASTS_M',
  /** refId of the consumer's days-until-violation query, when `days_until_violation` is set. */
  lastsQueryRef:: 'LASTSQ',
  /** `sli` label of the placeholder series in each annotation-only query. */
  placeholderSli:: '__none__',
  /** refId of the query holding the measured SLI, and of the reduce node over it. */
  sliQueryRef:: 'SLIQ',
  sliRef:: 'SLI',

  /**
   * "2.1 days until SLO violation", "5.3 hours …" or "40 minutes …", from three nodes
   * holding the same duration in days, hours and minutes. Grafana annotation templates
   * cannot do arithmetic (and `humanizeDuration` prints "2d 2h 24m 0s"), so the unit
   * conversions are math nodes and the template only picks one. Zero or less means the
   * budget is already spent: "SLO is being violated".
   *
   * `hours` and `minutes` are `<days>_H` and `<days>_M` (see `unitNodes`). `labelled`
   * guards on the capture having labels (see `captured`); cost.libsonnet turns it off,
   * since a CloudWatch total may carry none.
   */
  untilViolation(days, labelled = true)::
    local hours = days + '_H';
    local minutes = days + '_M';
    local pick =
      ('{{ if ge .Value 1.0 }}{{ printf "%%.1f days" .Value }} until SLO violation' +
       '{{ else if ge .Value %(hour)s }}{{ with $values.%(h)s }}{{ printf "%%.1f hours" .Value }}{{ end }} until SLO violation' +
       '{{ else if gt .Value 0.0 }}{{ with $values.%(m)s }}{{ printf "%%.0f minutes" .Value }}{{ end }} until SLO violation' +
       '{{ else }}SLO is being violated{{ end }}') % { h: hours, m: minutes, hour: '%.17g' % (1 / 24) };
    if labelled then $.captured(days, pick, '? until SLO violation')
    else '{{ with $values.%s }}%s{{ end }}' % [days, pick],

  /**
   * `present` with `.` set to `$values.<ref>` when this instance captured that refId,
   * `missing` when not. `$values` maps to a struct, so a missing refId is the zero
   * struct rather than nothing, and `with` alone cannot tell; a capture from these
   * rules always has labels, so an empty label set means missing.
   */
  captured(ref, present, missing)::
    '{{ with $values.%s }}{{ if .Labels }}%s{{ else }}%s{{ end }}{{ end }}' % [ref, present, missing],

  /** Math nodes converting the `days` node to hours and minutes, for `untilViolation`. */
  unitNodes(days):: [
    $.mathNode(days + '_H', '$%s * 24' % days),
    $.mathNode(days + '_M', '$%s * 1440' % days),
  ],

  mathNode(ref, expression):: {
    refId: ref,
    queryType: '',
    relativeTimeRange: { from: 0, to: 0 },
    datasourceUid: '__expr__',
    model: {
      refId: ref,
      type: 'math',
      datasource: { type: '__expr__', uid: '__expr__' },
      expression: expression,
    },
  },

  /**
   * The nodes behind "N days until SLO violation".
   *
   * By default a math expression over `B` (percent of the 30-day budget spent in the
   * long window): how many days a full budget lasts at the burn observed in that window.
   *
   *   pace  = B / (percent spent in the long window at exactly 1x)
   *   LASTS = 30 / pace, folded into one constant so it is a single division
   *
   * B is above the tier's threshold whenever a series exists, so it never divides by 0.
   *
   * With `days_until_violation` set, the consumer's own PromQL instead (say, the budget
   * left over the trailing 30 days divided by the burn over the last 6h), queried
   * instantly per SLI and reduced into `LASTS`. Tagged with `sli` the same way as the
   * measured SLI, so Grafana attaches it to the instance by label subset.
   *
   * Neither feeds the condition, which stays `C`.
   */
  lastsNodes(ds, o, slis, tier)::
    local onePacePct = 100 * tier.long_seconds / (30 * 86400);
    (
      if o.days_until_violation == null then [
        $.mathNode($.lastsRef, '%.10g / $B' % (30 * onePacePct)),
      ] else [
        $.instantNode(ds, $.lastsQueryRef, tier.interval_seconds, std.join('\n  or\n', [
          'label_replace(%s, "sli", "%s", "", "")' % [o.days_until_violation(s, tier), s.key]
          for s in slis
        ])),
        $.reduceNode($.lastsRef, $.lastsQueryRef),
      ]
    ),

  /**
   * An instant Prometheus query feeding the annotation only. It always returns a series:
   * Grafana makes the WHOLE evaluation NoData when any query comes back empty, which
   * would silence a firing alert over a missing annotation number. The placeholder's
   * `sli` matches no SLI, so it never attaches to an instance.
   */
  instantNode(ds, ref, interval_seconds, expr):: {
    refId: ref,
    queryType: '',
    relativeTimeRange: { from: interval_seconds, to: 0 },
    datasourceUid: ds.prometheus_uid,
    model: {
      refId: ref,
      expr: '%s\n  or\nlabel_replace(vector(NaN), "sli", "%s", "", "")' % [expr, $.placeholderSli],
      instant: true,
      range: false,
      interval: '',
      legendFormat: '',
    },
  },

  reduceNode(ref, of):: {
    refId: ref,
    queryType: '',
    relativeTimeRange: { from: 0, to: 0 },
    datasourceUid: '__expr__',
    model: {
      refId: ref,
      type: 'reduce',
      reducer: 'last',
      expression: of,
      datasource: { type: '__expr__', uid: '__expr__' },
    },
  },

  /**
   * The dashboard link: `{{ externalURL }}` (Grafana's own root URL, a template
   * function Grafana provides to annotations) + `/d/<dashboard_uid>`, over the tier's
   * long window, opened on the SLI's panel when the SLI names one
   * (`dashboard_panel_id`), plus `dashboard_query` (a template, e.g. a `var-chain`
   * parameter from `$labels`).
   */
  dashboardUrl(o, window, perSli)::
    local panels = perSli(function(s) if std.objectHas(s, 'dashboard_panel_id') then '&viewPanel=%d' % s.dashboard_panel_id else '');
    '{{ externalURL }}/d/%s?from=now-%s&to=now%s%s' % [o.dashboard_uid, window, panels, o.dashboard_query],

  /**
   * The SLI over the trailing 30 days (burn_rate.sli_30d_pct), the window the SLO is
   * judged on, for the annotation only: an instant query and a `Last` reduce, since
   * Grafana only captures single-number frames into `$values`. See `instantNode` for
   * why it can never make the evaluation NoData.
   */
  measuredNodes(ds, burnRate, slis, interval_seconds):: [
    $.instantNode(ds, $.sliQueryRef, interval_seconds, std.join('\n  or\n', [burnRate.sli_30d_pct(s) for s in slis])),
    $.reduceNode($.sliRef, $.sliQueryRef),
  ],

  /** The SLI's readable name: its `name`, else its key in title case. */
  sliName(sli)::
    local acronyms = ['api', 'aws', 'evm', 'http', 'rpc', 'sdk', 'sli', 'slo', 'ui'];
    local word(w) = if std.member(acronyms, w) then std.asciiUpper(w) else std.asciiUpper(w[0]) + w[1:];
    if std.objectHas(sli, 'name') then sli.name
    else std.join(' ', [word(w) for w in std.split(sli.key, '-') if w != '']),

  /** The objective as a percentage, without float noise: 0.999 is "99.9". */
  objectivePct(sli):: '%g' % (100 * sli.objective),

  /** The objective percent as a template float literal ("95.0"), for `lt`. */
  objectiveFloat(sli)::
    local p = $.objectivePct(sli);
    if std.length(std.findSubstr('.', p)) == 0 then p + '.0' else p,

  /** Decimal places in `objectivePct`; the measured SLI is printed with two more. */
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
    /** No longer rendered; see `dashboard_uid`. Kept so existing callers still evaluate. */
    dashboard_hint: '',
    /**
     * UID of the dashboard the description links to ("Dashboard: https://…/d/<uid>?…").
     * Empty drops the line. An SLI may set `dashboard_panel_id` to open its panel.
     */
    dashboard_uid: '',
    /**
     * Extra query parameters for that link, starting with `&`. A Grafana template, so it
     * can carry the burning dimension, e.g.
     * `'{{ if $labels.chain_id }}&var-chain={{ $labels.chain_id | urlquery }}{{ end }}'`.
     */
    dashboard_query: '',
    /**
     * Optional `function(sli, tier)` returning PromQL for the days left until `sli`
     * violates its SLO, per dimension (aggregated like `sli.bad`). It must return a
     * series for every dimension that can fire: Grafana makes the whole evaluation
     * NoData when any query is empty. Null keeps the default, how long a full 30-day
     * budget lasts at the burn over the tier's long window (see `lastsNodes`).
     */
    days_until_violation: null,
    /**
     * The burn_rate module. Overridable so a consumer can retune the tier table
     * (`defaultBurnRate + { tiers:: [...] }`) without forking this file, and so the
     * tests can inject fixtures.
     */
    burn_rate: defaultBurnRate,
  },
}
