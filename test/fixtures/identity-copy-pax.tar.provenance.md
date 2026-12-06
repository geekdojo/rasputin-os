# Provenance of identity-copy-pax.tar (geekdojo/geekdojo-brain#1009, F-1009-05)

The fixture is the identity pre-update copy in the producer's real format,
written once by the control plane's own writeColdCopy with
identityCopyLayout("26.8.2") (geekdojo/geekdojo-brain#1008), so the version
gate's tests restore the bytes the api writes rather than a copy this repo
made: PAX headers with sub-second mtimes, a directory member for every
directory (identity/data itself and the empty pg_tblspc included), numeric
uid and gid, each entry's own mode bits (postgresql.auto.conf at 0640), and
identity/keycloak-version last, holding 26.8.2 with no newline. The data is
synthetic: PG_VERSION holds 18, every other file a FIXTURE line.

- control plane commit: geekdojo/rasputin-control-plane c644294d
- go: go version go1.27.1 darwin/arm64
- sha256: d5016649cf7f2cb537fdc94a8c7b32c332f445572cf0e10b98ed5879799c2bda  identity-copy-pax.tar

Command, from a scratch export of that commit (nothing committed to the
control plane):

    git -C rasputin-control-plane archive c644294d | tar -x -C SCRATCH
    cp zz_fixture_gen_test.go SCRATCH/api/internal/storage/
    cd SCRATCH/api && FIXTURE_OUT=OUT/identity-copy-pax.tar \
        go test ./internal/storage -run TestGenerateIdentityPAXFixture -count=1

zz_fixture_gen_test.go:

    package storage
    
    import (
    	"os"
    	"path/filepath"
    	"testing"
    )
    
    // TestGenerateIdentityPAXFixture writes rasputin-os's
    // test/fixtures/identity-copy-pax.tar with the producer's own writeColdCopy
    // and identityCopyLayout (geekdojo/geekdojo-brain#1009, F-1009-05).
    func TestGenerateIdentityPAXFixture(t *testing.T) {
    	out := os.Getenv("FIXTURE_OUT")
    	if out == "" {
    		t.Skip("FIXTURE_OUT unset")
    	}
    	d := filepath.Join(t.TempDir(), "data")
    	for _, dir := range []string{"", "base", "base/1", "global", "pg_tblspc", "pg_wal"} {
    		if err := os.Mkdir(filepath.Join(d, dir), 0o700); err != nil {
    			t.Fatal(err)
    		}
    	}
    	files := map[string]string{
    		"PG_VERSION":          "18\n",
    		"base/1/1259":         "FIXTURE-relation-bytes\n",
    		"global/pg_control":   "FIXTURE-control-bytes\n",
    		"pg_wal/000000010000000000000001": "FIXTURE-wal-bytes\n",
    		"postgresql.auto.conf": "# FIXTURE\n",
    	}
    	for n, b := range files {
    		if err := os.WriteFile(filepath.Join(d, n), []byte(b), 0o600); err != nil {
    			t.Fatal(err)
    		}
    	}
    	// One file at a mode other than 0600, so mode bits are carried.
    	if err := os.Chmod(filepath.Join(d, "postgresql.auto.conf"), 0o640); err != nil {
    		t.Fatal(err)
    	}
    	f, err := os.OpenFile(out, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
    	if err != nil {
    		t.Fatal(err)
    	}
    	if _, err := writeColdCopy(f, d, identityCopyLayout("26.8.2")); err != nil {
    		t.Fatal(err)
    	}
    	if err := f.Close(); err != nil {
    		t.Fatal(err)
    	}
    }
