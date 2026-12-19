package core

import "testing"

// TestCacheNonBlocking checks that independent line misses overlap: the L1 has
// MshrD MSHRs and a second line must be accepted while the first is in flight.
// (Seriaising these was a real bug: it made every cache-miss hit look like a
// serialized 12-cycle stall.)
func TestCacheNonBlocking(t *testing.T) {
	const missLat = 12
	c := newCache("t", 64, 8, 64, 1, 8)
	a := uint64(0x80000000)
	b := a + uint64(c.sets*c.lineBytes) // different line, same set

	ready, miss, newMiss, ok := c.lookup(a, 0, missLat)
	if !ok || !miss || !newMiss || ready != 0+missLat {
		t.Fatalf("first miss ready=%d miss=%v new=%v ok=%v", ready, miss, newMiss, ok)
	}
	// Same line while in flight merges onto the existing MSHR.
	if r2, m2, n2, ok2 := c.lookup(a+8, 1, missLat); !ok2 || !m2 || n2 || r2 != 0+missLat {
		t.Fatalf("merge ready=%d miss=%v new=%v ok=%v", r2, m2, n2, ok2)
	}
	// A different line gets its own MSHR and its own (later) fill time.
	if r3, m3, n3, ok3 := c.lookup(b, 2, missLat); !ok3 || !m3 || !n3 || r3 != 2+missLat {
		t.Fatalf("second line ready=%d miss=%v new=%v ok=%v", r3, m3, n3, ok3)
	}

	c.tick(missLat - 1)
	if c.resident(a) || c.resident(b) {
		t.Fatal("line installed before fill latency")
	}
	c.tick(missLat)
	if !c.resident(a) {
		t.Fatal("first line not installed at its fill time")
	}
	if c.resident(b) {
		t.Fatal("second line installed early")
	}
	c.tick(2 + missLat)
	if !c.resident(b) {
		t.Fatal("second line not installed at its fill time")
	}
	if ready, miss, _, ok := c.lookup(a, 2+missLat, missLat); !ok || miss || ready != 2+missLat+1 {
		t.Fatalf("hit after fill ready=%d miss=%v ok=%v", ready, miss, ok)
	}
}

// TestCacheMSHRExhaustion checks that a full MSHR file is reported, so the
// caller can stall the access instead of silently dropping it.
func TestCacheMSHRExhaustion(t *testing.T) {
	c := newCache("t", 64, 8, 64, 1, 2)
	if _, _, _, ok := c.lookup(0x1000, 0, 40); !ok {
		t.Fatal("MSHR 1 rejected")
	}
	if _, _, _, ok := c.lookup(0x2000, 0, 40); !ok {
		t.Fatal("MSHR 2 rejected")
	}
	if _, _, _, ok := c.lookup(0x3000, 0, 40); ok {
		t.Fatal("MSHR 3 accepted with only 2 MSHRs")
	}
}

// TestCacheLRU checks way replacement: with 2 ways per set, the line touched
// longest ago is the one evicted.
func TestCacheLRU(t *testing.T) {
	c := newCache("t", 1, 2, 64, 1, 8) // 1 KB, 2 ways, 64 B lines = 8 sets
	// All addresses map to the same set, with different tags.
	addr := func(tag int) uint64 {
		return 0x80000000 + uint64(tag*c.sets*c.lineBytes)
	}
	install := func(a uint64, at int64) {
		if _, _, _, ok := c.lookup(a, at, 0); !ok {
			t.Fatalf("lookup %#x rejected", a)
		}
		c.tick(at)
	}
	install(addr(0), 0) // way 0
	install(addr(1), 1) // way 1
	if _, miss, _, _ := c.lookup(addr(0), 2, 0); miss {
		t.Fatal("addr(0) not resident")
	}
	install(addr(2), 3) // must evict addr(1), not addr(0)
	if _, miss, _, _ := c.lookup(addr(0), 4, 0); miss {
		t.Fatal("LRU kept the wrong line: addr(0) evicted")
	}
	if _, miss, _, _ := c.lookup(addr(1), 4, 0); !miss {
		t.Fatal("LRU did not evict addr(1)")
	}
}
