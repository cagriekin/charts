package pgconf

import (
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"

	"github.com/cagriekin/pg-ha-agent/internal/atomicfile"
)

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
// rewrites this file wholesale on ALTER SYSTEM. A missing file has nothing to remove.
func RemoveRecoveryTargets(confPath string) ([]string, error) {
	fi, err := os.Stat(confPath)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("stat %s: %w", confPath, err)
	}
	data, err := os.ReadFile(confPath)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", confPath, err)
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
	if err := atomicfile.Write(confPath, []byte(content), fi.Mode().Perm()); err != nil {
		return nil, fmt.Errorf("write %s: %w", confPath, err)
	}
	return removed, nil
}

// RecoveryTargets returns the recovery_target* settings postgresql.auto.conf carries, lowercased,
// once each, without changing the file (#406 review). A missing file carries none.
func RecoveryTargets(confPath string) ([]string, error) {
	data, err := os.ReadFile(confPath)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", confPath, err)
	}
	var names []string
	for _, ln := range strings.Split(string(data), "\n") {
		if m := recoveryTargetRe.FindStringSubmatch(ln); m != nil {
			name := strings.ToLower(m[1])
			if !slices.Contains(names, name) {
				names = append(names, name)
			}
		}
	}
	return names, nil
}

// HasStopTarget reports whether names (from RecoveryTargets) include a setting that stops
// recovery at a point. recovery_target_action, _inclusive and _timeline only qualify one.
func HasStopTarget(names []string) bool {
	for _, n := range names {
		switch n {
		case "recovery_target", "recovery_target_lsn", "recovery_target_name", "recovery_target_time", "recovery_target_xid":
			return true
		}
	}
	return false
}

var recoveryTargetActionRe = regexp.MustCompile(`(?i)^[ \t]*recovery_target_action(?:[ \t]*=|[ \t]+)[ \t]*'?([a-z]*)`)

// PauseRecoveryTargetAction rewrites an explicit recovery_target_action other than 'pause' to
// 'pause' and reports whether it changed the file (#406 review). A node that keeps a restore's
// target must not end recovery on its own at the target: unless it holds the leader lease at that
// moment, 'promote' brings it up as a second writer. Paused there it stays read-only, and pg_ctl
// promote ends the recovery once it holds the lease. 'pause' needs hot_standby = on; with it off
// PostgreSQL shuts down at the target instead. An absent setting already means 'pause'. Same rules
// as RemoveRecoveryTargets: postmaster stopped, file mode kept.
func PauseRecoveryTargetAction(confPath string) (bool, error) {
	fi, err := os.Stat(confPath)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("stat %s: %w", confPath, err)
	}
	data, err := os.ReadFile(confPath)
	if err != nil {
		return false, fmt.Errorf("read %s: %w", confPath, err)
	}
	lines := strings.Split(string(data), "\n")
	changed := false
	for i, ln := range lines {
		m := recoveryTargetActionRe.FindStringSubmatch(ln)
		if m == nil || strings.EqualFold(m[1], "pause") {
			continue
		}
		lines[i] = "recovery_target_action = 'pause'"
		changed = true
	}
	if !changed {
		return false, nil
	}
	if err := atomicfile.Write(confPath, []byte(strings.Join(lines, "\n")), fi.Mode().Perm()); err != nil {
		return false, fmt.Errorf("write %s: %w", confPath, err)
	}
	return true, nil
}
