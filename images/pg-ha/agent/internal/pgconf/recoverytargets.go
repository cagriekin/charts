package pgconf

import (
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"strings"

	"github.com/cagriekin/pg-ha-agent/internal/atomicfile"
)

// readWithMode reads a file and its permission bits from one open handle, so a replace between a
// stat and a read cannot turn "missing, nothing to do" into a hard error. A missing file returns
// an error satisfying os.IsNotExist.
func readWithMode(path string) ([]byte, os.FileMode, error) {
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, 0, err
		}
		return nil, 0, fmt.Errorf("open %s: %w", path, err)
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, 0, fmt.Errorf("stat %s: %w", path, err)
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return nil, 0, fmt.Errorf("read %s: %w", path, err)
	}
	return data, fi.Mode().Perm(), nil
}

var recoveryTargetRe = regexp.MustCompile(`(?i)^[ \t]*(recovery_target(?:_[a-z]+)?)(?:[ \t]*=|[ \t]+)`)

// RemoveRecoveryTargets removes every recovery_target* setting from postgresql.auto.conf and
// returns the names removed, once each.
//
// pgBackRest's restore writes the target there (`recovery_target_time`,
// `recovery_target_action = 'promote'`, ...) and nothing removes it after the restore promotes.
// PostgreSQL ignores it on a primary but honours it on every later recovery of that directory,
// standby mode included, and pg_basebackup copies the file to every clone. A standby carrying a
// past target stops at its first newer commit and promotes: a second writer (#406).
//
// recovery_target_timeline goes too, deliberately. It does not stop recovery, but a restore's
// `--target-timeline` pin copied to a standby keeps it off every timeline a later failover
// creates, and the default ('latest') is what a streaming standby in this cluster needs.
//
// The caller runs with the postmaster stopped, the same rule as RemoveRecoveryConfig: PostgreSQL
// rewrites this file wholesale on ALTER SYSTEM. A missing file has nothing to remove. Which starts
// keep the settings is the caller's rule (#406): only the targeted restore's own start.
func RemoveRecoveryTargets(confPath string) ([]string, error) {
	data, mode, err := readWithMode(confPath)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var removed []string
	kept := make([]string, 0)
	for _, ln := range strings.Split(string(data), "\n") {
		if m := recoveryTargetRe.FindStringSubmatch(ln); m != nil {
			name := strings.ToLower(m[1])
			if !slices.Contains(removed, name) {
				removed = append(removed, name)
			}
			continue
		}
		kept = append(kept, ln)
	}
	if len(removed) == 0 {
		return nil, nil
	}
	content := strings.TrimRight(strings.Join(kept, "\n"), "\n") + "\n"
	// The file's own mode, not 0600: a cluster initialised with group access (initdb -g) keeps
	// it 0640 for group readers such as a backup sidecar (#406 review).
	if err := atomicfile.Write(confPath, []byte(content), mode); err != nil {
		return nil, fmt.Errorf("write %s: %w", confPath, err)
	}
	return removed, nil
}
