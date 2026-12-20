# Provenance of openbao-policy-2026.11.3/ (geekdojo/geekdojo-brain#1189, TC-1189-34)

The secrets store policy text a store initialised by release 2026.11.3
holds: its author's, its provisioner's and its app-key policy, byte for
byte. `test/store-unit-functional.sh` initialises a store from these files
(TC-1189-34's run 1), then starts it again on the pinned api tarball's text.
The fixture is kept here because, once the pins move, the pinned tarball no
longer carries this text.

- control plane tag: geekdojo/rasputin-control-plane v2026.11.3
  (commit 059a932d8dee531c06412c988062a4d2cbecb5ac)
- each file is `api/internal/secretstore/storepolicy/<name>.hcl` at that tag
- the same three files are byte-identical at v2026.12.0

sha256:

    e2f7512471f703d0ec8dbfb0d99a1a0fedc4302284fbfd90e5364ea0ffd5593e  rasputin-author.hcl
    d09e71c5a169ff03d469ea4e0311a5f03cd7253ee5aed7e12565f3c0ec4329c8  rasputin-provisioner.hcl
    ded565033c556ecf7004903140fde26c9456f8b25a0f900f6b442f14f68d3627  rasputin-app-keys.hcl

Command:

    for f in rasputin-author rasputin-provisioner rasputin-app-keys; do
        git -C rasputin-control-plane show \
            "v2026.11.3:api/internal/secretstore/storepolicy/$f.hcl" \
            > "test/fixtures/openbao-policy-2026.11.3/$f.hcl"
    done
