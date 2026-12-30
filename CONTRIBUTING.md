# Contributing to Highwater

Use [private reporting](SECURITY.md) for security problems.
For other issues, include the macOS and Xcode versions, steps to repeat the
problem and the result you expected. Use sample projects and data.

## Make a change

1. Create a branch. Keep each change focused on one problem.
2. Add a test for the behavior you changed. Use temporary directories for file tests.
3. If you change the Xcode file list or build settings, update `project.yml`.
   Run `xcodegen generate` and include the generated project changes.
4. Run `Scripts/check` and `Scripts/release` on a Mac. See the
   [build instructions](GUIDE.md#build-and-launch) for the prerequisites.
5. In the pull request, describe the change and give the test results.
   List any tests you could not run.

## Protect private data

Use a GitHub no-reply email address if you want to keep your email private.
Review the files and commit metadata before you push. Keep local paths, client
settings, credentials, raw logs and build products out of the repository.

Install [Gitleaks](https://github.com/gitleaks/gitleaks) 8.30.1 or later.
Run these checks before you commit and before you push.

```sh
git diff --cached --stat
gitleaks git --pre-commit --staged --redact .
gitleaks git --redact --log-opts="--all" .
```

GitHub Actions scans the history on each push and pull request.
If a scan finds a real credential, revoke it and remove it from the affected
commits before you share the branch.

## Check a release

`Scripts/release` checks the app signature, privacy manifest and executable
paths. To check an extracted copy, run the following commands.

```sh
codesign --verify --deep --strict Highwater.app
Scripts/check-release Highwater.app
```

Keep debug symbols, build logs and the rest of the build directory private.
The local build uses an ad hoc signature. It is for local testing.

## Publish a signed release

The release workflow runs on a version tag in the upstream repository. The
maintainer must set five GitHub Actions secrets in that repository.

| Name | Value |
| --- | --- |
| `CSC_LINK` | Base64 of a Developer ID Application certificate and private key in PKCS#12 format |
| `CSC_KEY_PASSWORD` | Password for the PKCS#12 file |
| `APPLE_API_KEY_P8` | App Store Connect team API key in PEM format |
| `APPLE_API_KEY_ID` | ID of that key |
| `APPLE_API_ISSUER` | Issuer ID for that team |

Keep signing files and passwords outside the checkout. Use the same Apple team
for future releases. The CLI and app both need a Developer ID signature.

1. Change the marketing version and build number in `project.yml`. Run
   `xcodegen generate`. Add a matching version heading to [CHANGELOG.md](CHANGELOG.md).
2. Commit the changes to `main`. Run `Scripts/check` and `Scripts/release`.
3. Run `Scripts/publish`. It checks the version, pushes the commit and tag,
   and starts the Mac release workflow. Never move a published tag.
4. Check the workflow result. It signs the helper and app, submits the app to Apple,
   attaches the ticket and creates the ZIP. It then signs and notarizes the disk
   image. Both files must pass Gatekeeper checks before publication.
5. Run `Scripts/verify-download 0.1.0` with the published version. This checks
   both public files, their checksums, the signatures and the notarization tickets.

For a local signing test, build with `Scripts/release`. Set `HW_NOTARY_PROFILE`
to the name of your Keychain profile and run `Scripts/distribute 0.1.0` with
the current version. Set `HW_SIGN_IDENTITY` if you have more than one Developer
ID Application identity. This submits the files to Apple and keeps the results
in the ignored `.build-local/release` directory. It does not create a GitHub release.

## Update the website

Edit the static files in `docs/`. Open `index.html` in a browser for a quick preview.
Use only the sample data from the demo screens in product graphics.
The website workflow publishes this directory to GitHub Pages after a change
on `main`. It checks the published release assets before adding download links.
Run the website workflow again after withdrawing a release.

Run the Mac release workflow manually on `main` for a build check without
signing credentials. Only a version tag can start the signing job.
