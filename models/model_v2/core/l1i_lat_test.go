package core

import (
	"testing"

	"openpif/modelv2/cfg"
)

// TestL1IHitLatencyContract pins the explicit L1I request-to-data latency:
// spec/design/microarch/l1i_parallel_tag.md §10 defines a 2-cycle hit (1 cycle
// tag-word read with the 8-way compare/way select, 1 cycle data read), and the
// model must expose exactly that through cfg.L1IHitLatency rather than folding
// it into another stage parameter.
func TestL1IHitLatencyContract(t *testing.T) {
	for _, lat := range []int{1, 2, 3} {
		c := cfg.Default()
		c.L1IHitLatency = lat
		core := New(c)
		if core.l1i.hitLat != int64(lat) {
			t.Fatalf("L1I hitLat=%d, want knob %d", core.l1i.hitLat, lat)
		}
		// Cold access: the fill latency is separate; then a resident-line hit
		// must take exactly hitLat cycles from the request.
		const line = uint64(0x80000000)
		if _, _, _, ok := core.l1i.lookup(line, 0, 0); !ok {
			t.Fatal("cold lookup rejected")
		}
		core.l1i.tick(10)
		now := int64(10)
		ready, miss, _, ok := core.l1i.lookup(line, now, 0)
		if !ok || miss {
			t.Fatalf("resident lookup miss=%v ok=%v", miss, ok)
		}
		if ready-now != int64(lat) {
			t.Fatalf("request->data latency %d, want %d", ready-now, lat)
		}
	}

	// The model point must carry the contract value.
	if got := cfg.OPENPIF().L1IHitLatency; got != 2 {
		t.Fatalf("openpif_cand_b L1IHitLatency=%d, want 2", got)
	}
}
