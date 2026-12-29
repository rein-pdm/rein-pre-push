# pre-push

A [Rein](https://github.com/rein-lang/rein) program that keeps a repository's pre-push hook under 10 minutes, one gate at a time. A slow pre-push hook blocks every push. This program checks the hook, and opens one pull request for the first missing gate. Start it again after each pull request.

1. The repo has no pre-push hook that runs its checks: `hook/add`.
2. The hook does not measure its own run time, or does not fail above 600 seconds: `budget/enforce`.
3. Independent read-only checks run one after another: `steps/parallelize`.
4. Slow steps run for every change, even when the change touches no file they cover: `steps/scope`.
5. A clean run of the hook on the default branch takes more than 600 seconds: `steps/trim`.
6. All gates pass: `delivery/verify` runs the hook again on a clean clone. When the run passes 600 seconds, `delivery/fix` cuts the slowest step in one pull request. When the hook fails on the clean clone, the run ends with a verdict that names the failing step, or the dependency install failure when the install itself failed, and lists the hook exit code and each step's time.

No gate drops a check to meet the budget. Each pull request measures the hook's total time before and after the change, and writes both numbers, with each step's time, in the pull request body.

## Scripts

- `scripts/hook-facts.sh <repo-path> [--measure]` prints one JSON object. It names the hook system and its files, lists the steps the hook runs, and reports hints for a timing guard, parallel checks and changed-file scope. With `--measure`, it runs the hook once in a temporary clone of the default branch and reports the total seconds. It never pushes.

Find the program folder with `rein list -l pre-push`.

## Install

```sh
rein install -g github:tupe12334/rein-pre-push#v0.1.2
```

## Use

```sh
rein step pre-push --input repo=<owner/repo>
```

## Develop

Run `rein check .` before you push.

## License

[PolyForm Shield 1.0.0](LICENSE).
