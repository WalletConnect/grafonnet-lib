// Renders the rule groups and both panels from fixture SLIs, which is where every
// assert in burn_rate.libsonnet fires, and then guards the two properties of the
// rendered ALERT that no other test in this directory can see.
//
// promtool evaluates PromQL, so burn_rate_test.yaml and friends cover the expressions
// and nothing else. The annotation templates and the rule's failure states are Grafana
// concerns; they render here or they are unchecked, and both of the things guarded
// below shipped to production once already.
local sloRule = import '../rule.libsonnet';
local sloPanels = import '../panels.libsonnet';
local fixtures = import 'fixtures.libsonnet';
local ds = { prometheus: { type: 'prometheus', uid: 'p' }, prometheus_uid: 'p' };

local groups = sloRule.ruleGroups(ds, 'folder', fixtures.slis, {
  name_prefix: 'Prod',
  labels: { environment: 'prod' },
  priority_label: 'og_priority',
  dimension_template: '{{ if $labels.route }} on route {{ $labels.route }}{{ end }}',
  dashboard_hint: 'then the per-route panel.',
});

local rules = std.flattenArrays([g.rules for g in groups]);
local annotations = std.flattenArrays([[r.annotations.summary, r.annotations.description] for r in rules]);

// In Grafana alerting `$value` is a STRING — the rendering of every captured value,
// `[ var='B' labels={...} value=12.3 ]` — so a float verb applied to it produces
// `%!f(string=...)`, or `%!f(string=)` when nothing was captured. The float lives at
// `$values.<refId>.Value`; see the `budgetPct` note in rule.libsonnet.
//
// Counted rather than pattern-matched, so the guard holds whatever the prose around it
// becomes and whatever verb a future edit reaches for: every `$value` in a rendered
// annotation has to be the prefix of a `$values`.
local noBareValue(s) =
  std.length(std.findSubstr('$value', s)) == std.length(std.findSubstr('$values', s));

assert std.all([noBareValue(a) for a in annotations]) :
       'slo/rule.libsonnet: annotation uses a bare `$value`, which is a string in ' +
       'Grafana and renders as %!f(string=...) under a float verb. Use ' +
       '`$values.<refId>.Value` — see `budgetPct`.';

// A 30-day budget rule that could not evaluate has said nothing about the budget.
// Leaving this at the library default (`Error`) makes Grafana raise a DatasourceError
// carrying these annotations, i.e. page the service on-call with every field empty.
assert std.all([r.exec_err_state == 'OK' for r in rules]) :
       'slo/rule.libsonnet: burn-rate rules must not alert on evaluation errors; ' +
       'monitor rule health via grafana_alerting_rule_evaluation_failures_total instead.';

// The description is short lines, not prose: how long until the SLO is violated (or
// that it already is), then the SLI over the trailing 30 days against the objective.
// A slow-burn tier reading "1x, exhausts the month in 30 days" was once taken as
// harmless while the budget was really going 1.3x, so the time must come from the
// observed burn (LASTS) and the SLI from a measurement (SLI, a reduce over SLIQ), with
// `C` still the condition. The exact rendered text is pinned by render_test.go.
local refs(r) = [d.refId for d in r.data];
assert std.all([
  std.all([std.member(refs(r), ref) for ref in [
    sloRule.lastsRef,
    sloRule.lastsHoursRef,
    sloRule.lastsMinutesRef,
    sloRule.sliRef,
    sloRule.sliQueryRef,
  ]]) && r.condition == 'C'
  for r in rules
]) : 'slo/rule.libsonnet: every burn-rate rule needs the LASTS(_H/_M), SLIQ and SLI nodes, with C as the condition.';
assert std.all([
  local lines = std.split(r.annotations.description, '\n');
  std.length(std.findSubstr('$values.' + sloRule.lastsRef + ' }}', lines[0])) == 1 &&
  std.length(std.findSubstr('SLO is being violated', lines[0])) == 2 &&
  lines[1] == '' &&
  std.startsWith(lines[2], 'SLI: ') && std.length(std.findSubstr('$values.' + sloRule.sliRef, lines[2])) > 0 &&
  std.startsWith(lines[3], 'SLO: ')
  for r in rules
]) : 'slo/rule.libsonnet: the description must open with the time left, then the SLI and SLO lines.';
// 3d at 1x is 10% of the month, so a full budget lasts 300 / B days.
local slow = [r for r in rules if r.labels.long_window == '3d'][0];
local node(r, ref) = [d for d in r.data if d.refId == ref][0];
assert node(slow, sloRule.lastsRef).model.expression == '300 / $B' : node(slow, sloRule.lastsRef).model.expression;
assert node(slow, sloRule.lastsHoursRef).model.expression == '$LASTS * 24';
assert node(slow, sloRule.lastsMinutesRef).model.expression == '$LASTS * 1440';
// The SLI is over the trailing 30 DAYS, the window the SLO is judged on, tagged with
// `sli` only (see burn_rate.sli_30d_pct), with a placeholder so the query is never
// empty, reduced to one number so Grafana captures it.
local sliq = node(slow, sloRule.sliQueryRef).model.expr;
assert std.length(std.findSubstr('[30d]', sliq)) > 0 && std.length(std.findSubstr('[3d]', sliq)) == 0 : sliq;
assert std.length(std.findSubstr('"objective"', sliq)) == 0;
assert std.endsWith(sliq, 'label_replace(vector(NaN), "sli", "__none__", "", "")');
assert node(slow, sloRule.sliQueryRef).model.instant;
assert node(slow, sloRule.sliRef).model.type == 'reduce' && node(slow, sloRule.sliRef).model.expression == sloRule.sliQueryRef;
// No dashboard line unless a dashboard UID is given.
assert std.all([std.length(std.findSubstr('Dashboard:', r.annotations.description)) == 0 for r in rules]);

// Per-SLI text, chosen by the `sli` label: a default name from the key, the objective
// without float noise, and the objective as a float literal for the template's `lt`.
assert sloRule.sliName({ key: 'rpc-chain-latency' }) == 'RPC Chain Latency';
assert sloRule.sliName({ key: 'x', name: 'Custom' }) == 'Custom';
assert sloRule.objectivePct({ objective: 0.9999 }) == '99.99';
assert sloRule.objectiveDecimals({ objective: 0.95 }) == 0;
assert sloRule.objectiveFloat({ objective: 0.95 }) == '95.0';
assert sloRule.objectiveFloat({ objective: 0.999 }) == '99.9';

// `days_until_violation` swaps the LASTS math node for the consumer's query.
local hooked = sloRule.rule(ds, 'folder', [fixtures.plain], sloRule.defaults.burn_rate.tiers[0], {
  days_until_violation: function(sli, tier) 'my_days{sli_key="%s"}' % sli.key,
});
assert node(hooked, sloRule.lastsRef).model.type == 'reduce';
assert node(hooked, sloRule.lastsRef).model.expression == sloRule.lastsQueryRef;
assert std.startsWith(node(hooked, sloRule.lastsQueryRef).model.expr, 'label_replace(my_days{sli_key="plain"}, "sli", "plain", "", "")');

// `annotation` serves a consumer's own rule: its description reads the given days
// node, and its data adds that node's hour/minute companions and the SLI nodes, but no
// LASTS of its own.
local ext = sloRule.annotation(ds, [fixtures.plain], {}, '6h', 300, 'DAYS');
assert std.length(std.findSubstr('$values.DAYS }}', ext.description)) == 1;
assert std.length(std.findSubstr('LASTS', ext.description)) == 0;
assert [d.refId for d in ext.data] == ['DAYS_H', 'DAYS_M', sloRule.sliQueryRef, sloRule.sliRef] : [d.refId for d in ext.data];

// Recording the 30-day bad count is opt-in (`recorded_events.bad_metric`), so a
// consumer that records it itself never gets a second rule writing the same series.
local br = sloRule.defaults.burn_rate;
local withEvents = br { recorded_events:: { metric: 'm', interval: '1h', lookback: '2h' } };
assert std.length(withEvents.recording_group([fixtures.plain]).rules) == 1;
local withBad = br { recorded_events:: { metric: 'm', bad_metric: 'b', interval: '1h', lookback: '2h' } };
assert [r.record for r in withBad.recording_group([fixtures.plain]).rules] == ['m', 'b'];

// The dashboard link: Grafana's own URL, the UID, the tier's window, the SLI's panel
// and the consumer's extra parameters.
local linked = sloRule.rule(ds, 'folder', [fixtures.plain { dashboard_panel_id: 7 }], sloRule.defaults.burn_rate.tiers[0], {
  dashboard_uid: 'svc-prod',
  dashboard_query: '{{ if $labels.route }}&var-route={{ $labels.route | urlquery }}{{ end }}',
});
assert std.endsWith(
  linked.annotations.description,
  '\n\nDashboard: {{ externalURL }}/d/svc-prod?from=now-1h&to=now&viewPanel=7{{ if $labels.route }}&var-route={{ $labels.route | urlquery }}{{ end }}'
) : linked.annotations.description;

{
  groups: groups,
  burn_panel: sloPanels.burn_rate(ds, fixtures.slis, { dimension_word: 'route' }),
  budget_panel: sloPanels.budget_remaining(ds, fixtures.slis, { dimension_word: 'route' }),
}
