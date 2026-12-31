package valgate_test

import (
	"testing"
	"time"

	"cosmossdk.io/math"
	sdk "github.com/cosmos/cosmos-sdk/types"
	"github.com/stretchr/testify/require"
)

// TestDailyBondUTCDayBoundary pins down WHEN the §6 counter rolls over (asked in public review of the
// testnet, 12/2026): it is keyed on the BLOCK time's UTC day (unix/86400), so the whole cap is spent at
// 23:59:59 UTC, still spent one second earlier, and fully available again at exactly 00:00:00 UTC —
// not at local midnight, not 24 h after the first charge. The precompile wrapper
// (CapEnforcingStakingMsgServer) calls this same CheckAndRecordDailyBond, so this covers both paths.
func TestDailyBondUTCDayBoundary(t *testing.T) {
	ctx, k := setupKeeper(t) // default cap 50 GMB/day
	va := sdk.ValAddress([]byte("day-boundary-valoper"))
	cap50 := math.NewInt(50).Mul(oneGmb)
	at := func(s string) sdk.Context {
		tm, err := time.Parse(time.RFC3339, s)
		require.NoError(t, err)
		return ctx.WithBlockTime(tm)
	}

	// 21:00 UTC: spend 30.
	require.NoError(t, k.CheckAndRecordDailyBond(at("2026-12-31T21:00:00Z"), va, math.NewInt(30).Mul(oneGmb)))
	// 22:30 UTC = 00:30 in Bulgaria (local midnight passed) — SAME UTC day: only 20 left.
	require.Equal(t, math.NewInt(20).Mul(oneGmb), k.RemainingDailyBond(at("2026-12-31T22:30:00Z"), va),
		"local midnight does not reset the counter; only the UTC day does")
	// 23:59:59 UTC: exactly the remaining 20 fits, then the day is spent ...
	last := at("2026-12-31T23:59:59Z")
	require.NoError(t, k.CheckAndRecordDailyBond(last, va, math.NewInt(20).Mul(oneGmb)), "exactly up to the cap")
	require.True(t, k.RemainingDailyBond(last, va).IsZero())
	// ... and 1 wei more in the same last second is refused (and records nothing).
	require.Error(t, k.CheckAndRecordDailyBond(last, va, math.NewInt(1)), "1 wei over the cap")
	require.True(t, k.RemainingDailyBond(last, va).IsZero())

	// 00:00:00 UTC, one second later: a new day — the full cap is back.
	first := at("2027-01-01T00:00:00Z")
	require.Equal(t, cap50, k.RemainingDailyBond(first, va), "rolls over at exactly 00:00:00 UTC")
	require.NoError(t, k.CheckAndRecordDailyBond(first, va, cap50), "the whole cap again")
	require.Error(t, k.CheckAndRecordDailyBond(first, va, math.NewInt(1)))

	// A charge late on day N never leaks into day N+1 (the stored day is compared, not elapsed time):
	// 23:59:59 + 50 spent above; 00:00:01 the next day sees only that day's own 50.
	require.True(t, k.RemainingDailyBond(at("2027-01-01T00:00:01Z"), va).IsZero())
	require.Equal(t, cap50, k.RemainingDailyBond(at("2027-01-02T00:00:00Z"), va))
}
