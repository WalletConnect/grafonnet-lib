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

// The description is short lines, not prose: how long the budget lasts at the burn the
// alert OBSERVED, then the measured SLI against the objective. A slow-burn tier reading
// "1x, exhausts the month in 30 days" was once taken as harmless while the budget was
// really going 1.3x, so the days must come from the observed burn (LASTS, a math node
// over `B`) and the SLI from a measurement (SLI, a reduce over the SLIQ query), with
// `C` still the condition.
local refs(r) = [d.refId for d in r.data];
assert std.all([
  std.member(refs(r), sloRule.lastsRef) && std.member(refs(r), sloRule.sliRef) &&
  std.member(refs(r), sloRule.sliQueryRef) && r.condition == 'C'
  for r in rules
]) : 'slo/rule.libsonnet: every burn-rate rule needs the LASTS, SLIQ and SLI nodes, with C as the condition.';
assert std.all([
  local lines = std.split(r.annotations.description, '\n');
  std.startsWith(lines[0], '{{ with $values.%s }}' % sloRule.lastsRef) &&
  std.length(std.findSubstr(' days until SLO violation: ', lines[0])) == 1 &&
  lines[1] == '' &&
  std.startsWith(lines[2], 'SLI: ') && std.length(std.findSubstr('$values.' + sloRule.sliRef, lines[2])) > 0 &&
  std.startsWith(lines[3], 'SLO: ')
  for r in rules
]) : 'slo/rule.libsonnet: the description must open with the days left, then the SLI and SLO lines.';
// 3d at 1x is 10% of the month, so a full budget lasts 300 / B days.
local slow = [r for r in rules if r.labels.long_window == '3d'][0];
local node(r, ref) = [d for d in r.data if d.refId == ref][0];
assert node(slow, sloRule.lastsRef).model.expression == '300 / $B' : node(slow, sloRule.lastsRef).model.expression;
// The SLI query is the measured ratio over the LONG window, tagged with `sli` only (see
// burn_rate.measured_pct), reduced to one number so Grafana captures it.
assert std.length(std.findSubstr('[3d]', node(slow, sloRule.sliQueryRef).model.expr)) > 0;
assert std.length(std.findSubstr('"objective"', node(slow, sloRule.sliQueryRef).model.expr)) == 0;
assert node(slow, sloRule.sliQueryRef).model.instant;
assert node(slow, sloRule.sliRef).model.type == 'reduce' && node(slow, sloRule.sliRef).model.expression == sloRule.sliQueryRef;

// Per-SLI text, chosen by the `sli` label: a default name from the key, the objective
// without float noise, the SLI one decimal finer than it, and an optional threshold.
assert sloRule.sliName({ key: 'rpc-chain-latency' }) == 'RPC Chain Latency';
assert sloRule.sliName({ key: 'x', name: 'Custom' }) == 'Custom';
assert sloRule.objectivePct({ objective: 0.9999 }) == '99.99';
assert sloRule.objectiveDecimals({ objective: 0.95 }) == 0;
local single = sloRule.rule(ds, 'folder', [fixtures.plain { threshold: '< 500ms' }], sloRule.defaults.burn_rate.tiers[0], {
  dimension_template: ' on {{ $labels.route }}',
  dashboard_hint: '',
});
local expected = std.join('\n', [
  '{{ with $values.LASTS }}{{ printf "%.1f" .Value }}{{ else }}?{{ end }} days until SLO violation: Plain on {{ $labels.route }}',
  '',
  'SLI: {{ with $values.SLI }}{{ printf "%.1f" .Value }}{{ else }}?{{ end }}% < 500ms',
  'SLO: 99% < 500ms',
]);
assert single.annotations.description == expected : single.annotations.description;
local multi = [r for r in rules if r.labels.long_window == '1h'][0].annotations.description;
assert std.length(std.findSubstr('{{ if eq $labels.sli "plain" }}Plain{{ else if eq $labels.sli "by-route" }}By Route', multi)) == 1 : multi;
assert std.endsWith(multi, '\n\nDashboard: SLIs row at 1h, then the per-route panel.') : multi;

{
  groups: groups,
  burn_panel: sloPanels.burn_rate(ds, fixtures.slis, { dimension_word: 'route' }),
  budget_panel: sloPanels.budget_remaining(ds, fixtures.slis, { dimension_word: 'route' }),
}
