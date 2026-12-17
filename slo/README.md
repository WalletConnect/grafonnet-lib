# `slo/` — multiwindow multi-burn-rate SLO alerting

Approach 6 from the Google SRE Workbook chapter
[Alerting on SLOs](https://sre.google/workbook/alerting-on-slos/), as reusable Jsonnet.

Three alert rules cover every SLO a service has — one per burn tier — instead of one
hand-tuned threshold per metric. Severity tracks **how soon the objective breaks**, not
which indicator is burning:

| Tier | Burn | Windows | Priority | 30-day budget gone in |
|---|---|---|---|---|
| fast | 14.4x | 1h + 5m | P0 | ~2.1 days |
| slow | 6x | 6h + 30m | P1 | ~5 days |
| budget | 1x | 3d + 6h | P3 | 30 days — i.e. the objective is simply being missed |

| File | What it is |
|---|---|
| `burn_rate.libsonnet` | The mechanics: tier table, budget sizing, the PromQL conditions. Start here — the design rationale lives in its comments. |
| `rule.libsonnet` | Turns tiers + your SLIs into Grafana Unified Alerting rule groups. |
| `panels.libsonnet` | The burn-rate chart and the error-budget bar gauge. |
| `tests/` | promtool suites over the shipping expressions, driven by fixture SLIs. |

## What you supply

An **SLI table**: a list of objects, each with an objective and two PromQL **counts** per
window. Everything here counts events against a budget; nothing takes a rate.

```jsonnet
{
  key: 'api-availability',            // lands on the alert as the `sli` label
  objective: 0.99,                    // a RATIO, not a percentage
  objective_text: '99% of requests non-5xx',
  bad(w):: 'sum(increase(http_requests_total{code=~"5.."}[%s]))' % w,
  events(w):: 'sum(increase(http_requests_total[%s]))' % w,
  // tiers: ['budget'],               // optional; see "Loose objectives" below
  // name: 'API Availability',        // optional; defaults to the key in title case
  // threshold: '< 500ms',            // optional; printed after the SLI and SLO percents.
  //                                  // A template, so a per-dimension threshold can read
  //                                  // a label: '{{ with $labels.t }}< {{ . }}{{ end }}'
}
```

Each alert's description is a few short lines, e.g.:

```
2.1 days until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)

SLI: 95.42% < 500ms
SLO: 95% < 500ms

Dashboard: https://<grafana>/d/blockchainapi-prod?from=now-3d&to=now&var-chain=eip155%3A100
```

- The SLI is over the trailing 30 days, the window the SLO is judged on
  (`burn_rate.sli_30d_pct`, read from the recording rules when `recorded_events` is set).
  Below the objective, the first line is `SLO is being violated: …`.
- The time is in days, hours or minutes. By default it is how long a full 30-day budget
  lasts at the burn over the tier's long window; set `days_until_violation` to supply your
  own PromQL (e.g. budget left ÷ current burn).
- A consumer's own SLO rule (e.g. a budget-aware runway rule with a `DAYS` node) gets the
  same text from `sloRule.annotation(ds, slis, opts, window, interval_seconds, 'DAYS')`:
  merge its `description` into the rule's annotations and its `data` into the rule's data.
  `DAYS` of 0 or less reads `SLO is being violated`.
- The 30-day SLI reads a recorded 30-day bad count when `recorded_events.bad_metric` is
  set (opt-in, `recording_group` then records it); otherwise it scans 30 days live.
- The dashboard line appears when `dashboard_uid` is set. The link is built from
  Grafana's `externalURL`, opens the SLI's `dashboard_panel_id` if it has one, and appends
  `dashboard_query` (a template, e.g. a `var-` parameter from `$labels`).

`bad` and `events` **must aggregate identically** — same `by` labels — because they are
divided and `and`-ed, and a mismatch silently drops every series.

## Wiring it up

```jsonnet
local sloRule   = import 'grafonnet-lib/slo/rule.libsonnet';
local sloPanels = import 'grafonnet-lib/slo/panels.libsonnet';
local slis      = import 'slis.libsonnet';

// Alerts: yields one rule group PER TIER, so concatenate rather than append.
{
  rule_groups: [ appAlerts.ruleGroup(...) ] + sloRule.ruleGroups(ds, folder_uid, slis, {
    name_prefix:    vars.envCapitalized,
    labels:         vars.labels,
    priority_label: 'og_priority',        // default 'priority'
    dimension_template: '{{ if $labels.chain_id }} on chain {{ $labels.chain_id }}{{ end }}',
    dashboard_uid:  'blockchainapi-' + vars.environment,
  }),
}

// Panels:
sloPanels.burn_rate(ds, slis, { dimension_word: 'chain' })        { gridPos: pos._1 },
sloPanels.budget_remaining(ds, slis, { dimension_word: 'chain' }) { gridPos: pos_short._2 },
```

If your Terraform enumerates rule groups statically — it usually must, because the names
become `for_each` keys and cannot be known after apply — list all three group names
(`SLO Fast Burn`, `SLO Slow Burn`, `SLO Error Budget`) there too. A group that renders
but is not listed is silently never provisioned.

## Cutting query cost: record the 30-day count

Every burn condition sizes its budget from `increase(events[30d])`, and spends it twice
per SLI per tier, every evaluation. That one term is almost all of what these rules cost
on a Prometheus that bills per sample read (AMP's QuerySamplesProcessed) — ~95% on
pay-core prod. Opt in to reading it from a recording rule instead:

```jsonnet
local burnRate = (import 'grafonnet-lib/slo/burn_rate.libsonnet') + {
  recorded_events:: { metric: 'slo:events:increase30d', interval: '1h', lookback: '2h15m' },
};

// Pass the same burnRate everywhere the budget is computed, or the panels and the
// rules size it differently:
sloRule.ruleGroups(ds, folder_uid, slis, { burn_rate: burnRate, ... })
sloPanels.burn_rate(ds, slis, { burn_rate: burnRate, ... })

// And provision this group on the Prometheus the rules query (one Prometheus
// rule-group namespace, e.g. `aws_prometheus_rule_group_namespace`):
std.manifestYamlDoc({ groups: [burnRate.recording_group(slis)] })
```

Firing behaviour is unchanged while the recording rule runs (`tests/recorded_events_test.yaml`).
If it stops, or has not run yet, the budget falls back to the 1d/1h projections — the
young-series estimate — rather than disarming the rules (`tests/recorded_fallback_test.yaml`).

## Cost budgets: `cost.libsonnet`

The same multiwindow shape applied to a service's whole AWS bill against a monthly
budget in dollars. It reads one CloudWatch metric holding the account's cost per billed
hour (pay-core's `terraform/cost-reporter` publishes it from Cost Explorer) and yields
one rule group: three tiers (3x over 24h+6h at P2, 1.5x over 72h+12h and 1x over
7d+24h at P3) plus a guard that fires when the metric stops arriving.

```jsonnet
local cost = import 'grafonnet-lib/slo/cost.libsonnet';
cost.ruleGroup({ budget_usd: 1375, datasource_uid: ds.cloudwatch_uid, folder_uid: folder_uid,
                 name_prefix: vars.envCapitalized, labels: vars.labels })
```

Every window ends 14h back (`settle_hours`): Cost Explorer reports late, and a window
over unsettled hours under-reads spend. So nothing here fires sooner than about a day
after a regression starts. The queries use CloudWatch metric-search mode, so a consumer
that patches every CloudWatch model into SQL mode must skip models that already set
`metricQueryType`. Dashboard panels from the same budget and tiers: `cost.hourlyPanel(opts)` (hourly cost
with a line at each tier's pace), `cost.monthPanel(opts)` and `cost.trailingPanel(opts)`
(spend this month and over the trailing 30 days, as gauges against the budget). Tested
by `tests/cost_smoke.jsonnet`.

## Things that will bite you

**Read `burn_rate.libsonnet`'s header before tuning anything.** The tier percentages are
derived from the burn multiples; changing one without the other makes the panel's
threshold lines disagree with the rules.

**Loose objectives cannot fire the fast tiers, and this is arithmetic.** A 25% error
budget cannot be over-spent inside an hour: even a total outage spends 0.56% of the month
against the fast tier's 2%. Floors are 93.06% for 14.4x and 83.33% for 6x. An SLI below
those **must** declare `tiers: ['budget']`; `burn_rate.tier_feasible` fails the render
otherwise, deliberately, because the alternative is a rule that looks like coverage and
can never fire.

**The noise floor guards BAD events, never traffic** (`min_bad_events`, default 2). A
floor on request volume silences a total outage on a quiet dimension exactly as
effectively as it silences one stray error.

**Override, don't fork.** Every knob is a hidden field:
`burnRate + { min_bad_events:: 3 }`, or pass `burn_rate:` to `rule.libsonnet` /
`panels.libsonnet` to use a retuned tier table.

**A compliance tile and a burn rate answer different questions.** A 95% objective grants
a 5% budget, so an indicator at 94% is missing its SLO while being nowhere near a page.
Ship `panels.libsonnet` alongside your tiles or on-call will conflate the two.

## Testing

```sh
cd slo/tests
jsonnet -o /dev/null smoke.jsonnet          # renders rules + panels from fixtures
jsonnet -S -m . render_rules.jsonnet        # emits promtool rule files
promtool test rules *_test.yaml
```

The suites test the **mechanics** against fixture SLIs — window arithmetic, budget
sizing, the noise floor, expression splicing, the sparse-denominator hazard, and that the
panels agree with the rules about the size of the budget. Whether *your* objective is the
right number is your repo's business and belongs in your repo's tests.

Requires **go-jsonnet** (`brew install go-jsonnet`), matching Terraform's
`alxrem/jsonnet` provider. The C++ build renders these fine but differs on stack depth
for large dashboards.
