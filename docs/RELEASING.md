# Releasing AudioRouter

Everything runs from one Mac, because the signing keys never leave it. Pull requests
check the Debug build, unit tests without sanitizers, translations, and the website.
Changes to audio sources, integration tests, or workflows also run real routing on macOS 26.

CI on `main` runs the full ARM64 suite with ASan, UBSan and TSan, the universal
release build, translations, the screenshot compile check, the unsigned release dry run
and cask lint, and real routing on macOS 15 and 26. Publish only after CI passes on
`main` for the exact commit used to build the release.

## What installed copies depend on

Never change these. `release.sh` refuses to build if they do change:

- Bundle ID `dev.raidr.audiorouter` and team `WV8SAHT65Z`.
- Update feed `https://audiorouter-app.vercel.app/appcast.xml`.
- Sparkle public key in `Info.plist`.
- Every published download address, including the first ones at
  `https://audiorouter-app.vercel.app/AudioRouter-<version>.dmg`. The old Vercel domain
  redirects permanently to `https://audiorouter.raidrdev.com`, where Cloudflare Pages serves
  the files and `site/_redirects` sends old downloads to GitHub.

## Requirements

- Xcode and `brew install xcodegen gh`.
- The "Developer ID Application" certificate in the keychain.
- Notarization credentials: `xcrun notarytool store-credentials "AudioRouter-notary" --apple-id … --team-id WV8SAHT65Z`.
- The Sparkle private key at `~/.config/audiorouter/sparkle_ed25519_private_key`.

## Steps

1. In `project.yml`, raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`. Both must grow.
   `build` refuses a version or build number that ever reached people, even if it was withdrawn:
   it looks at the release tags and at the history of the feed, so it needs the network and a
   full clone.
2. In `CHANGELOG.md`, describe the version under `## [x.y.z] - date`. That text becomes the
   GitHub notes and what the updater shows. `build` refuses to start without a date.
3. Update the README and both languages of the site in `site-src/`. Set `DESCRIBES` in
   `site-src/build.py` to the version the pages describe and run `python3 site-src/build.py`.
   The generated draft notice and download link use the version still on offer in the appcast.
   Run `./release.sh dry-run` to build, package and check everything without release keys or
   uploads. Open a release preparation PR against `main` and merge after review.
4. On a clean `main`, `./release.sh build` signs, notarizes and leaves the result in
   `build/release/<version>`. Install that disk image and try it.
5. `./release.sh draft` uploads it as a **draft**. Review it on GitHub and publish it only
   after the CI run for the exact commit used to build it has passed on `main`.
6. `./release.sh appcast` downloads the public file, checks it's the one you built and adds it
   to `site/appcast.xml`, and rebuilds the website and the README's notice with the new version.
   The site build generates `site/_redirects` for every version in the feed, so the download
   addresses on the old domain keep resolving.
   Commit it. If it fails halfway, fix the cause and run it again.
7. Deploy `site/` to the Cloudflare Pages project `audiorouter`. Before deploying, check that
   `site/release.json` has `"ready": true`. The repository's GitHub Actions only check the site.
   In Cloudflare, check **Workers & Pages → audiorouter → Settings → Builds & deployments**
   for Git integration and automatic production deployments. If enabled for the production
   branch, pushing the appcast commit can offer the update immediately. Keep draft builds off
   production. For a manual deployment from the release commit at the repository root, run:

   ```sh
   python3 site-src/build.py --check &&
     grep -q '"ready": true' site/release.json &&
     npx wrangler pages deploy site --project-name audiorouter --branch main
   ```

   Use the production branch shown in Pages if it differs from `main`. Cloudflare serves the
   update; Vercel keeps redirecting the old domain.

8. `./release.sh verify` downloads every published version and checks its size and signature,
   and that the feed and the home page people get are the ones in the repository, not a draft.

When a release is published, CI checks its disk image (`./release.sh verify-release v<x.y.z>`)
and runs step 8. At that point the new version isn't on offer yet, so it checks the site that
is still there.

## Going back

If something is wrong after step 7, open **Workers & Pages → audiorouter → Deployments**.
Choose the previous successful production deployment and select **Rollback to this
deployment**. For an authenticated CLI rollback, list production deployments and pass the
previous deployment ID to the Pages API:

```sh
npx wrangler pages deployment list --project-name audiorouter --environment production
curl --fail-with-body --request POST \
  --header "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/pages/projects/audiorouter/deployments/${DEPLOYMENT_ID}/rollback"
curl -fsSL https://audiorouter-app.vercel.app/appcast.xml | grep shortVersionString
```

Feed, pages and old downloads go back together. Then revert the commit of step 6 in
`main`, so the repository agrees with the site and `./release.sh verify` passes. If Pages
deploys from Git automatically, check the production site again after the revert builds.

Leave the release on GitHub, because someone may be downloading it. Copies that already updated
don't go back: they need a new version with a build number higher than the one that was withdrawn.
After withdrawing 0.3.0 (5), the fix is 0.3.1 (6). `build` and `appcast` refuse 0.3.1 (5): the
feed would accept it, but the copies that already have build 5 would never see it.

## Repeatable builds

Sparkle is pinned to an exact version, and `build-info.json` records the commit, Xcode, macOS
and Sparkle used. Building the same commit gives the same app, but not the same bytes: Apple's
signature and notarization include the date. The published SHA-256 identifies the file.

## Once: earlier versions

Versions up to 0.2.1 were only on the website. `scripts/backfill-releases.sh <folder with the
DMGs>` checks the original files against their published signatures and shows the plan. Adding
`--create-drafts` uploads them as drafts for you to publish.

**Publish them before deploying the site from a clean checkout**: the disk images aren't in Git,
so until then the old download addresses only work if the files are in `site/` when you deploy.

## Homebrew

`build/release/<version>/audiorouter.rb` is a ready-made cask for your own tap
(`RaidrDev/homebrew-tap`). It isn't published anywhere yet.
