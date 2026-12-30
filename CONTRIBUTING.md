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
   [build instructions](README.md#build-and-launch) for the prerequisites.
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
