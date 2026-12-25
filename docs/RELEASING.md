# Releasing AudioRouter

Everything runs from one Mac, because the signing keys never leave it. CI checks the same
steps without them on every pull request.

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
3. `./release.sh dry-run` builds, packages and checks everything without your keys and without
   sending anything out. Merge to `main`.
4. On a clean `main`, `./release.sh build` signs, notarizes and leaves the result in
   `build/release/<version>`. Install that disk image and try it.
5. `./release.sh draft` uploads it as a **draft**. Review it on GitHub and publish it.
6. `./release.sh appcast` downloads the public file, checks it's the one you built and adds it
   to `site/appcast.xml`, and rebuilds the website and the README's notice with the new version.
   Commit it. If it fails halfway, fix the cause and run it again.
7. Deploy the site: `cd site && vercel --prod`, then
   `vercel alias set <deployment> audiorouter-app.vercel.app`. **This is what offers the update
   to everyone.** Vercel refuses a production deployment while the pages describe a version
   newer than the one in the appcast (`DESCRIBES` in `site-src/build.py`). Until then every
   page carries a draft notice.
8. `./release.sh verify` downloads every published version and checks its size and signature,
   and that the feed and the home page people get are the ones in the repository, not a draft.

When a release is published, CI checks its disk image (`./release.sh verify-release v<x.y.z>`)
and runs step 8. At that point the new version isn't on offer yet, so it checks the site that
is still there.

## Going back

If something is wrong after step 7, point the domain at the production deployment that was
there before:

```sh
cd site
vercel ls --prod                                                  # find the previous one
vercel alias set <previous deployment> audiorouter-app.vercel.app
curl -s https://audiorouter-app.vercel.app/appcast.xml | grep shortVersionString
```

Feed, pages and old downloads go back together, at once, with nothing to build. Don't edit the
feed instead: the home page would keep offering the broken disk image. Then revert the commit of
step 6 in `main`, so the repository says the same as the site and `./release.sh verify` passes.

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
