package store

import "testing"

func TestMigrationsParseAndOrder(t *testing.T) {
	migs, err := LoadMigrations()
	if err != nil {
		t.Fatal(err)
	}
	if len(migs) < 3 {
		t.Fatalf("expected >= 3 migrations, got %d", len(migs))
	}
	for i := 1; i < len(migs); i++ {
		if migs[i-1].Version >= migs[i].Version {
			t.Fatalf("migrations not ordered: %s >= %s", migs[i-1].Version, migs[i].Version)
		}
	}
	if !migs[2].NoTransaction {
		t.Errorf("0003 should be no-transaction")
	}
}

func TestParseDirectives(t *testing.T) {
	m := ParseMigration("0009_x.sql", "-- zdp:phase=contract\n-- zdp:no-transaction\nALTER TABLE t DROP COLUMN c;\n-- zdp:phase=expand\n")
	if m.Phase != "contract" || !m.NoTransaction {
		t.Fatalf("got %+v", m)
	}
}
