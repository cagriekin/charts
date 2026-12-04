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

// stopTargets are the settings that end recovery early; the other recovery_target_* settings
// (_action, _inclusive, _timeline) only qualify one of them or pick a timeline.
var stopTargets = []string{"recovery_target", "recovery_target_lsn", "recovery_target_name", "recovery_target_time", "recovery_target_xid"}

// HasStopTarget reports whether postgresql.auto.conf sets a recovery stop target. A missing file
// sets none.
func HasStopTarget(confPath string) (bool, error) {
	data, err := os.ReadFile(confPath)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("read %s: %w", confPath, err)
	}
	for _, ln := range strings.Split(string(data), "\n") {
		m := recoveryTargetRe.FindStringSubmatch(ln)
		if m == nil || !slices.Contains(stopTargets, strings.ToLower(m[1])) {
			continue
		}
		// An empty value ('') is PostgreSQL's "unset", not a target.
		if v := strings.TrimSpace(ln[len(m[0]):]); v != "" && v != "''" {
			return true, nil
		}
	}
	return false, nil
}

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
