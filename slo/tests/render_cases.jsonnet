// Descriptions for render/render_test.go, which executes them the way Grafana does and
// pins the text an on-call actually reads. Rendered with
// `jsonnet -o render_cases.generated.json render_cases.jsonnet`.
//
// The latency SLI mirrors blockchain-api's per-chain one, with its dimension template,
// so the examples read like the real alert.
local cost = import '../cost.libsonnet';
local sloRule = import '../rule.libsonnet';
local fixtures = import 'fixtures.libsonnet';
local ds = { prometheus_uid: 'p' };
local tiers = sloRule.defaults.burn_rate.tiers;
local budget = [t for t in tiers if t.key == 'budget'][0];
local fast = [t for t in tiers if t.key == 'fast'][0];

local latency = {
  key: 'rpc-chain-latency',
  name: 'RPC Chain Latency',
  objective: 0.95,
  objective_text: '95% of RPC requests within the chain threshold',
  threshold: '< 500ms',
  bad(w):: 'sum by (chain_id) (increase(latency_total{result="over"}[%s]))' % w,
  events(w):: 'sum by (chain_id) (increase(latency_total[%s]))' % w,
  tiers: ['budget'],
};

{
  latency: sloRule.rule(ds, 'f', [latency], budget, {
    dimension_template: '{{ if $labels.chain_name }} on {{ $labels.chain_name }} ({{ $labels.chain_id }}){{ else if $labels.chain_id }} on chain {{ $labels.chain_id }}{{ end }}',
    dashboard_uid: 'blockchainapi-prod',
    dashboard_query: '{{ if $labels.chain_id }}&var-chain={{ $labels.chain_id | urlquery }}{{ end }}',
  }).annotations.description,
  // A consumer's own budget-aware rule, whose `DAYS` node holds days until violation.
  runway: sloRule.annotation(ds, [latency], {
    dimension_template: '{{ if $labels.chain_name }} on {{ $labels.chain_name }} ({{ $labels.chain_id }}){{ end }}',
  }, '6h', 300, 'DAYS').description,
  // A threshold that differs per dimension, read from an instance label the consumer
  // attaches (blockchain-api's per-chain latency threshold).
  labelled_threshold: sloRule.annotation(ds, [latency { threshold: '{{ with $labels.latency_threshold }}< {{ . }}{{ end }}' }], {
    dimension_template: '{{ if $labels.chain_name }} on {{ $labels.chain_name }} ({{ $labels.chain_id }}){{ end }}',
  }, '6h', 300, 'DAYS').description,
  multi: sloRule.rule(ds, 'f', fixtures.slis, fast, {
    dimension_template: '{{ if $labels.route }} on route {{ $labels.route }}{{ end }}',
  }).annotations.description,
  cost: [
    r.annotations.description
    for r in cost.ruleGroup({ budget_usd: 720, datasource_uid: 'cw' }).rules
    if r.name == ' - Cost fast burn'
  ][0],
}
