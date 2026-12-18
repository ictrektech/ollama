package llm

import (
	"os"
	"testing"
	"time"
)

func TestWeightProgressAcrossStallWindows(t *testing.T) {
	root := t.TempDir()
	for _, d := range []string{"fd", "fdinfo"} {
		if err := os.Mkdir(root+"/"+d, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/nfs/weights", root+"/fd/4"); err != nil {
		t.Fatal(err)
	}
	p := &loadProgress{root: root, files: map[string]bool{"/nfs/weights": true}, peak: map[string]uint64{}}
	now := time.Now()
	check := func(file, data string, want bool) {
		t.Helper()
		if err := os.WriteFile(root+"/"+file, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		now = now.Add(4 * time.Minute)
		if p.advanced(now, 5*time.Minute) != want {
			t.Fatalf("unexpected progress on %s %s", file, data)
		}
	}
	check("fdinfo/4", "pos:\t20\n", true)
	check("fdinfo/4", "pos:\t21\n", true)
	check("smaps", "0123-ffff r--p 0 0 0 /nfs/weights\nRss: 42 kB\n", true)
	check("smaps", "0123-ffff r--p 0 0 0 /nfs/weights\nRss: 43 kB\n", true)
	check("smaps", "0123-ffff r--p 0 0 0 /other\nRss: 80 kB\n", false)
	check("fdinfo/4", "pos:\t20\n", false)
	check("fdinfo/4", "pos:\t21\n", false)
	check("stat", "1 (runner name) S 1 2 3 4 5 6 7 8 9", true)
	check("stat", "1 (runner name) S 1 2 3 4 5 6 8 8 9", false)
}
