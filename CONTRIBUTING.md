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

## Publish a source release

1. Update the marketing version and build number in `project.yml`. Run `xcodegen generate`. Add a matching version heading and user instructions to [CHANGELOG.md](CHANGELOG.md).
2. Run `Scripts/check` and `Scripts/release`. The local build checks the privacy manifest, bundled helper and executable paths. Keep build products and logs out of Git.
3. Commit and push to `main`. Check **Mac build** and **Secret scan** on GitHub.
4. Run `Scripts/publish` from a clean checkout of the upstream repository. It checks the version and branch, then pushes the version tag. Never move a published tag.
5. Check **Source release** on GitHub. It uses the changelog for release notes. GitHub provides the ZIP and tar.gz source archives. Extract an archive and run `./Scripts/install` to check the instructions.

## Update the website

Edit the static files in `docs/`. Open `index.html` in a browser for a quick preview.
Use only the sample data from the demo screens in product graphics.
The website workflow publishes this directory to GitHub Pages after a change
on `main`. The two **Build from source** links lead to the installation guide.
