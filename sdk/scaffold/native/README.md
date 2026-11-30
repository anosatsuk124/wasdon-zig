# {{id}} language pack for Wasdon

Start with `wasdon-language.toml`. Its first line points editors at the
manifest schema. Run `wasdon language context . --output context.json`
to inspect the actual values available to templates. The adjacent
`wasdon-context.schema.json` describes each field.

1. Replace the `TODO(lang)` compiler, version, type spellings, conversions
   and build command in the manifest. Use `wasdon language doctor .` to
   check that the toolchain resolves.
2. Rename the files in `templates/bindings/` and `templates/probe/` to the
   language's source filenames followed by `.mustache`. Fill in import
   declarations, typed wrappers and probe functions. Put common snippets in
   `templates/partials/` and hand-written library code in `library/`.
3. Implement the starter in `template/` and the ABI and Julia programs in
   their respective `conformance/` directories. The supplied metadata
   defines the fields and events for each program.
4. Run `wasdon language validate .` and `wasdon language conformance .
   --coverage all`. Document installation, the build command and the
   language's Udon library here before distributing the pack.
