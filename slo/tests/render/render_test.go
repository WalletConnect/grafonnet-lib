// Executes the SLO alert descriptions the way Grafana does, and pins the text an
// on-call reads. jsonnet can only check the template's shape; whether `lt`, the
// variable assignments and the nested `with`s render what was meant is only visible
// here. Run `jsonnet -o render_cases.generated.json render_cases.jsonnet` in slo/tests
// first.
//
// Grafana expands annotations with Prometheus' template expander: `$labels` and
// `$values` are variables set before the template, `$values.<refId>` has a float
// `.Value`, a refId that captured nothing is absent, and `externalURL` returns
// Grafana's root URL.
package render

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"text/template"
)

type value struct {
	Labels map[string]string
	Value  float64
}

func render(t *testing.T, tmpl string, labels map[string]string, values map[string]float64) string {
	t.Helper()
	vals := map[string]value{}
	for ref, v := range values {
		vals[ref] = value{Labels: labels, Value: v}
	}
	src := "{{ $labels := .Labels }}{{ $values := .Values }}" + tmpl
	parsed, err := template.New("description").Option("missingkey=zero").Funcs(template.FuncMap{
		"externalURL": func() string { return "https://grafana.example" },
	}).Parse(src)
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	var out strings.Builder
	if err := parsed.Execute(&out, map[string]any{"Labels": labels, "Values": vals}); err != nil {
		t.Fatalf("execute: %v", err)
	}
	return out.String()
}

// days, with the hours and minutes nodes Grafana would compute from it.
func lasts(ref string, days float64) map[string]float64 {
	return map[string]float64{ref: days, ref + "_H": days * 24, ref + "_M": days * 1440}
}

func with(m map[string]float64, ref string, v float64) map[string]float64 {
	m[ref] = v
	return m
}

func TestDescriptions(t *testing.T) {
	raw, err := os.ReadFile("../render_cases.generated.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases map[string]string
	if err := json.Unmarshal(raw, &cases); err != nil {
		t.Fatal(err)
	}
	gnosis := map[string]string{"sli": "rpc-chain-latency", "chain_id": "eip155:100", "chain_name": "Gnosis Chain Mainnet"}
	link := "\n\nDashboard: https://grafana.example/d/blockchainapi-prod?from=now-3d&to=now&var-chain=eip155%3A100"

	tests := []struct {
		name, tmpl string
		labels     map[string]string
		values     map[string]float64
		want       string
	}{
		{
			name: "days left", tmpl: cases["latency"], labels: gnosis,
			values: with(lasts("LASTS", 2.1), "SLI", 95.42),
			want:   "2.1 days until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 95.42% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			name: "under a day", tmpl: cases["latency"], labels: gnosis,
			values: with(lasts("LASTS", 0.4), "SLI", 95.11),
			want:   "9.6 hours until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 95.11% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			name: "under an hour", tmpl: cases["latency"], labels: gnosis,
			values: with(lasts("LASTS", 0.02), "SLI", 95.01),
			want:   "29 minutes until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 95.01% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			// Below the objective over 30 days: violated, whatever the burn says.
			name: "violated", tmpl: cases["latency"], labels: gnosis,
			values: with(lasts("LASTS", 27.5), "SLI", 94.5),
			want:   "SLO is being violated: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 94.50% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			// A days-until-violation hook reporting the budget as spent.
			name: "no budget left", tmpl: cases["latency"], labels: gnosis,
			values: lasts("LASTS", -0.5),
			want:   "SLO is being violated: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: ?% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			name: "nothing captured", tmpl: cases["latency"], labels: map[string]string{"sli": "rpc-chain-latency", "chain_id": "eip155:100"},
			values: map[string]float64{},
			want:   "? until SLO violation: RPC Chain Latency on chain eip155:100\n\nSLI: ?% < 500ms\nSLO: 95% < 500ms" + link,
		},
		{
			name: "consumer days, left", tmpl: cases["runway"], labels: gnosis,
			values: with(lasts("DAYS", 3.2), "SLI", 95.08),
			want:   "3.2 days until SLO violation: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 95.08% < 500ms\nSLO: 95% < 500ms",
		},
		{
			// A budget-aware rule reads 0 days once the budget is spent.
			name: "consumer days, spent", tmpl: cases["runway"], labels: gnosis,
			values: with(lasts("DAYS", 0), "SLI", 94.97),
			want:   "SLO is being violated: RPC Chain Latency on Gnosis Chain Mainnet (eip155:100)\n\nSLI: 94.97% < 500ms\nSLO: 95% < 500ms",
		},
		{
			name: "threshold from a label", tmpl: cases["labelled_threshold"],
			labels: map[string]string{"sli": "rpc-chain-latency", "chain_id": "eip155:5000", "chain_name": "Mantle Mainnet", "latency_threshold": "2s"},
			values: with(lasts("DAYS", 1.5), "SLI", 95.2),
			want:   "1.5 days until SLO violation: RPC Chain Latency on Mantle Mainnet (eip155:5000)\n\nSLI: 95.20% < 2s\nSLO: 95% < 2s",
		},
		{
			name: "several SLIs in one rule", tmpl: cases["multi"], labels: map[string]string{"sli": "by-route", "route": "/a"},
			values: with(lasts("LASTS", 3.5), "SLI", 99.31),
			want:   "3.5 days until SLO violation: By Route on route /a\n\nSLI: 99.31%\nSLO: 99%",
		},
		{
			name: "several SLIs, violated", tmpl: cases["multi"], labels: map[string]string{"sli": "by-route", "route": "/b"},
			values: with(lasts("LASTS", 3.5), "SLI", 98.96),
			want:   "SLO is being violated: By Route on route /b\n\nSLI: 98.96%\nSLO: 99%",
		},
		{
			name: "cost", tmpl: cases["cost"], labels: map[string]string{},
			values: with(lasts("DAYS", 0.75), "RATE", 40),
			want:   "18.0 hours until SLO violation: AWS spend\n\nSLI: $40.00/h over the 24h ending 14h ago\nSLO: $1.00/h ($720/month)\n\nCost Explorer: group by usage type, hourly, this account.",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := render(t, tc.tmpl, tc.labels, tc.values); got != tc.want {
				t.Errorf("got:\n%s\n\nwant:\n%s", got, tc.want)
			}
		})
	}
}
