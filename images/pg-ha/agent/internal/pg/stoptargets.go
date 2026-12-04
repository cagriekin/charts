package pg

import (
	"context"
	"fmt"
	"strings"
)

// StopTargetNames are the recovery_target_* settings that stop recovery at a point;
// recovery_target_action, _inclusive and _timeline only qualify one.
var StopTargetNames = []string{"recovery_target", "recovery_target_lsn", "recovery_target_name", "recovery_target_time", "recovery_target_xid"}

// EffectiveStopTargets returns the stop targets the server would start with on dataDir, read with
// `postgres -C` so postgresql.conf, every include and postgresql.auto.conf count, not just the one
// file the agent edits (#406 review). Any failure is returned: the caller refuses the start rather
// than guess that no target is set.
func EffectiveStopTargets(ctx context.Context, ex Exec, postgresBin, dataDir string) ([]string, error) {
	var set []string
	for _, n := range StopTargetNames {
		out, err := ex.Run(ctx, []string{"LC_ALL=C"}, postgresBin, "-D", dataDir, "-C", n)
		if err != nil {
			return nil, fmt.Errorf("postgres -C %s: %w", n, err)
		}
		if strings.TrimSpace(out) != "" {
			set = append(set, n)
		}
	}
	return set, nil
}
