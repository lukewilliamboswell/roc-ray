# URL parser fuzz target

This target checks that URLs accepted by the working tree’s `Url.parse`
and `Url.resolve` serialize to ASCII and round-trip through `Url.parse`.
It generates bounded byte lists and runs the URL operations on valid UTF-8.
The target performs no HTTP requests or DNS lookups.

Run from the repository root with Roc 0.1.0 or
`nightly-2026-11-30-67e986d` on Apple Silicon macOS. The first build resolves
the pinned roc-star 0.9.0 platform and its dependencies. Its published bundle
contains the fuzz runtime. [roc-star 0.9.0 release](https://github.com/lukewilliamboswell/roc-star/releases/tag/0.9.0)

Stage the current `Url.roc` beside the target so its local import uses the
working tree’s public parser. A Roc application has one platform dependency,
which is roc-star for this target.

```sh
target_dir=$(mktemp -d)
cp tests/url_fuzz/target.roc "$target_dir/main.roc"
cp platform/Url.roc "$target_dir/Url.roc"
(
    cd "$target_dir" || exit 1
    roc build --no-cache --fuzz main.roc --output=url-fuzz &&
    ./url-fuzz check --report-dir=check-report &&
    ./url-fuzz run --runs=4096 --time=8 --max-input-size=1024 --seed=1 --timeout=2 --report-dir=campaign-report
)
```

The executable and reports stay in `$target_dir`.
