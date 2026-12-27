---
paths:
  - ".github/workflows/release-linux.yml"
  - "scripts/build-release.sh"
  - "VERSION"
---

# Releases

No tag, release or announcement without the maintainer's explicit go-ahead (AGENTS.md, Releases).

- Tags are `V<version>-linux` (first: `V0.1.0-linux`), the same shape as the `windows` branch's `V<version>-windows`. A tag runs only the workflows in its own commit, so `main`'s `V*` release workflow never sees it. `VERSION` holds the version; the workflow refuses a tag that disagrees.
- `.github/workflows/release-linux.yml` runs the tests, builds `mole-<version>-linux-{x86_64,aarch64}.tar.gz` and `SHA256SUMS.txt` with `scripts/build-release.sh`, installs the archive for a fresh user, and creates a **draft** with `make_latest: false`: macOS installs read `releases/latest`, so a Linux release must never become it. The maintainer reads the draft and publishes it.
- Before tagging: the Test and Secrets runs on the commit to be tagged are green (`gh run list --repo tw93/Mole --branch linux --commit <sha>`).
- The published `mole` skill on `main` describes this CLI in `skills/mole/references/linux.md`: before tagging, its `Written against` line names the new version and every "from <version>" line is true for it.
- Publishing the draft: GitHub ignores `make_latest` while a release is a draft and defaults it to true when it is published, and the web page's "Set as the latest release" box can be ticked. Publish only with `gh release edit V<version>-linux --repo tw93/Mole --draft=false --latest=false`, then confirm `gh api repos/tw93/Mole/releases/latest --jq .tag_name` still names a macOS tag (no `-linux`); if it does not, run `gh release edit <that macOS tag> --repo tw93/Mole --latest` at once.
- After publishing, add all six release reactions as tw93 (`+1`, `laugh`, `heart`, `hooray`, `rocket`, `eyes`: `gh api -X POST repos/tw93/Mole/releases/<id>/reactions -f content=<r>`) and read them back; V0.2.0-linux and V0.3.0-linux first went out without them (maintainer 2026-11-02).
