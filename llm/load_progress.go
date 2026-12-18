package llm

import (
	"bufio"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// A runner can spend minutes faulting in mapped NFS weights without emitting
// another progress dot. Sample only the child, never host-wide network traffic.
type loadProgress struct {
	root  string
	files map[string]bool
	peak  map[string]uint64
	next  time.Time
}

func (s *llamaServerRunner) weightProgress() *loadProgress {
	if runtime.GOOS != "linux" || s.cmd == nil || s.cmd.Process == nil || s.launch.modelPath == "" {
		return nil
	}
	p := &loadProgress{root: "/proc/" + strconv.Itoa(s.cmd.Process.Pid), files: map[string]bool{}, peak: map[string]uint64{}}
	for _, path := range append([]string{s.launch.modelPath}, s.launch.projectors...) {
		p.files[path] = true
		if resolved, err := filepath.EvalSymlinks(path); err == nil {
			p.files[resolved] = true
		}
	}
	return p
}

func (p *loadProgress) advanced(now time.Time, interval time.Duration) bool {
	if p == nil || now.Before(p.next) {
		return false
	}
	p.next = now.Add(min(5*time.Second, interval/4))
	changed := false
	record := func(key string, n uint64) {
		if n > p.peak[key] {
			p.peak[key] = n
			changed = true
		}
	}
	// Sequential reads, including buffered reads which do not count as local disk IO.
	entries, _ := os.ReadDir(p.root + "/fd")
	for _, entry := range entries {
		path, err := os.Readlink(p.root + "/fd/" + entry.Name())
		if err != nil || !p.files[path] {
			continue
		}
		data, _ := os.ReadFile(p.root + "/fdinfo/" + entry.Name())
		line, _, _ := strings.Cut(string(data), "\n")
		if pos, ok := strings.CutPrefix(line, "pos:"); ok {
			n, _ := strconv.ParseUint(strings.TrimSpace(pos), 10, 64)
			record("pos:"+path, n)
		}
	}
	// mmap does not change the file offset. Track resident pages per mapping
	// and major faults (also advance under eviction or sliding window reads).
	f, err := os.Open(p.root + "/smaps")
	if err == nil {
		defer f.Close()
		scan := bufio.NewScanner(f)
		key := ""
		for scan.Scan() {
			line := scan.Text()
			if key != "" && strings.HasPrefix(line, "Rss:") {
				if fields := strings.Fields(line); len(fields) >= 2 {
					n, _ := strconv.ParseUint(fields[1], 10, 64)
					record(key, n)
				}
				key = ""
			} else if address, _, _ := strings.Cut(line, " "); strings.Contains(address, "-") {
				key = ""
				for file := range p.files {
					if strings.HasSuffix(line, " "+file) {
						key = address
						break
					}
				}
			}
		}
	}
	if data, err := os.ReadFile(p.root + "/stat"); err == nil {
		if i := strings.LastIndexByte(string(data), ')'); i >= 0 {
			fields := strings.Fields(string(data[i+1:]))
			if len(fields) > 9 {
				n, _ := strconv.ParseUint(fields[9], 10, 64)
				record("majflt", n)
			}
		}
	}
	return changed
}
