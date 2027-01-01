# catalogue

Renders the field catalogue in `resources/catalogue.json` as the generated
accessors in `lib/LibTmux/Fields.rakumod`, as the reference guide in
`docs/reference/catalogue.rakudoc`, as the capability manifest in
`capabilities.json`, or as a JSON manifest on standard output. `--check` fails
when the file named by `--output` differs from what the catalogue produces.

`capabilities.json` is what libtmux.org reads. It lists the capability entries
that name public APIs, and each entry's error is the one the library raises
when it refuses that entry. Never edit it by hand.

`ci.yml` checks the accessors and the reference, and this script's tests
compare the committed `capabilities.json` with what the catalogue produces.
Run the same commands, without `--check`, after editing the catalogue:

```console
$ raku -I. scripts/catalogue/catalogue.raku \
    --format=raku \
    --output=lib/LibTmux/Fields.rakumod
```

```console
$ raku -I. scripts/catalogue/catalogue.raku \
    --format=rakudoc \
    --output=docs/reference/catalogue.rakudoc
```

```console
$ raku -I. scripts/catalogue/catalogue.raku \
    --format=capabilities \
    --output=capabilities.json
```

Test that a stale file fails the check:

```console
$ raku -I. scripts/catalogue/tests/catalogue.rakutest
```
