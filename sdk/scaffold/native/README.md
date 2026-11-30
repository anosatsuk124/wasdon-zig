# {{id}} language pack for Wasdon

Start with `wasdon-language.toml`. Its first line points editors at the
manifest schema. Run `wasdon language context . --owner SystemMath --node DivRem
--limit 1 --pretty` to inspect one raw declaration and its typed wrapper. The adjacent
`wasdon-context.schema.json` describes each field.

1. Replace `TODO(lang)-compiler` and pin the tool version, release date and
   version check. Run `wasdon language doctor .` and install missing tools
   with `wasdon language setup .`.
2. Write the bare ABI program in `conformance/abi/` and replace the
   `TODO(lang)` build step. Run `wasdon language conformance . --case abi`.
3. Fill in the native type spellings and conversions. Rename the files in
   `templates/bindings/` and `templates/probe/` to the
   language's source filenames followed by `.mustache`. Fill in import
   declarations, typed wrappers and probe functions. Put common snippets in
   `templates/partials/` and hand-written library code in `library/`.
4. Implement the starter in `template/` and the benchmark in
   `conformance/julia/` using the bindings and library. Move the ABI program
   onto that API and rerun its case. Keep the fields in the supplied metadata.
5. Run `wasdon language validate .` and `wasdon language conformance .
   --coverage all`. Document installation, the build command and the
   language's Udon library here before distributing the pack.
