// Command build is the Go language pack's build helper.
//
// It scans project .go files for //wasdon:behaviour structs, generates
// udon_fields_gen.go and metadata.json, stages the sources when codegen is
// produced, and invokes TinyGo with GOROOT, WASMOPT, and PATH configured.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
)

type typeInfo struct {
	wasmType string
	metaType string
	isBool   bool
	isHandle bool
}

var goTypeInfo = map[string]typeInfo{
	"bool":                    {"int32", "bool", true, false},
	"int32":                   {"int32", "int", false, false},
	"uint32":                  {"uint32", "uint", false, false},
	"int64":                   {"int64", "SystemInt64", false, false},
	"float32":                 {"float32", "float", false, false},
	"float64":                 {"float64", "SystemDouble", false, false},
	"udon.String":             {"int32", "string", false, true},
	"udon.SystemObject":       {"int32", "object", false, true},
	"udon.GameObject":         {"int32", "gameobject", false, true},
	"udon.Transform":          {"int32", "transform", false, true},
	"udon.UdonBehaviour":      {"int32", "VRCUdonUdonBehaviour", false, true},
	"udon.IUdonEventReceiver": {"int32", "VRCUdonUdonBehaviour", false, true},
	"udon.VRCPlayerApi":       {"int32", "VRCSDKBaseVRCPlayerApi", false, true},
	"udon.ByteArray":          {"int32", "SystemByteArray", false, true},
	"udon.Int32Array":         {"int32", "SystemInt32Array", false, true},
	"udon.SingleArray":        {"int32", "SystemSingleArray", false, true},
	"udon.StringArray":        {"int32", "SystemStringArray", false, true},
}

type fieldSpec struct {
	goName     string
	goType     string
	key        string
	wasmType   string
	isBool     bool
	isHandle   bool
	setterName string
	meta       map[string]any
}

func exprString(e ast.Expr) string {
	switch t := e.(type) {
	case *ast.Ident:
		return t.Name
	case *ast.SelectorExpr:
		return exprString(t.X) + "." + t.Sel.Name
	default:
		return ""
	}
}

func parseDefault(raw, metaType string) (any, error) {
	switch raw {
	case "null":
		return nil, nil
	case "this":
		return "this", nil
	case "true":
		return true, nil
	case "false":
		return false, nil
	}
	switch metaType {
	case "int", "uint", "SystemInt32", "SystemInt64":
		v, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return nil, err
		}
		return v, nil
	case "float", "SystemSingle", "SystemDouble":
		v, err := strconv.ParseFloat(raw, 64)
		if err != nil {
			return nil, err
		}
		return v, nil
	default:
		return raw, nil
	}
}

func parseField(goName, goType, tagVal string) (fieldSpec, error) {
	rawParts := strings.Split(tagVal, ",")
	var parts []string
	for _, p := range rawParts {
		if s := strings.TrimSpace(p); s != "" {
			parts = append(parts, s)
		}
	}
	if len(parts) == 0 {
		return fieldSpec{}, fmt.Errorf("empty udon tag on field %s", goName)
	}
	key := parts[0]
	opts := map[string]string{}
	flags := map[string]bool{}
	for _, p := range parts[1:] {
		if k, v, ok := strings.Cut(p, "="); ok {
			opts[strings.TrimSpace(k)] = strings.TrimSpace(v)
		} else {
			flags[p] = true
		}
	}

	info, ok := goTypeInfo[goType]
	if !ok {
		if strings.HasPrefix(goType, "udon.") {
			info = typeInfo{"int32", strings.TrimPrefix(goType, "udon."), false, true}
		} else {
			return fieldSpec{}, fmt.Errorf("unsupported udon field Go type %q on %s", goType, goName)
		}
	}
	if t, ok := opts["type"]; ok {
		info.metaType = t
	}

	var setterName string
	if v, ok := opts["setter"]; ok {
		setterName = v
	} else if flags["setter"] {
		setterName = "set_" + key
	}

	source := map[string]any{
		"kind":   "import",
		"module": "wasdon.field",
		"name":   key,
	}
	if setterName != "" {
		source["setter"] = setterName
	}

	metaEntry := map[string]any{
		"source": source,
		"type":   info.metaType,
		"export": flags["export"],
	}
	if udonName, ok := opts["udonName"]; ok {
		metaEntry["udonName"] = udonName
	}
	if mode, ok := opts["sync"]; ok {
		metaEntry["sync"] = map[string]any{"enabled": true, "mode": mode}
	} else if flags["sync"] {
		metaEntry["sync"] = map[string]any{"enabled": true, "mode": "none"}
	}
	if rawDef, ok := opts["default"]; ok {
		val, err := parseDefault(rawDef, info.metaType)
		if err != nil {
			return fieldSpec{}, fmt.Errorf("invalid default %q on field %s: %w", rawDef, goName, err)
		}
		metaEntry["default"] = val
	}

	return fieldSpec{
		goName:     goName,
		goType:     goType,
		key:        key,
		wasmType:   info.wasmType,
		isBool:     info.isBool,
		isHandle:   info.isHandle,
		setterName: setterName,
		meta:       metaEntry,
	}, nil
}

func behaviourHeader(cg *ast.CommentGroup) (string, bool) {
	if cg == nil {
		return "", false
	}
	for _, c := range cg.List {
		if strings.HasPrefix(c.Text, "//wasdon:behaviour") {
			return strings.TrimSpace(strings.TrimPrefix(c.Text, "//wasdon:behaviour")), true
		}
	}
	return "", false
}

func scanProject(projectDir string) (string, map[string]any, error) {
	entries, err := os.ReadDir(projectDir)
	if err != nil {
		return "", nil, err
	}
	var goFiles []string
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".go") && e.Name() != "udon_fields_gen.go" {
			goFiles = append(goFiles, filepath.Join(projectDir, e.Name()))
		}
	}
	sort.Strings(goFiles)

	syncMode := "none"
	pkgName := "main"
	usesUdon := false
	var fields []fieldSpec

	fset := token.NewFileSet()
	for _, path := range goFiles {
		file, err := parser.ParseFile(fset, path, nil, parser.ParseComments)
		if err != nil {
			return "", nil, fmt.Errorf("parse %s: %w", path, err)
		}
		if file.Name != nil {
			pkgName = file.Name.Name
		}
		for _, decl := range file.Decls {
			gen, ok := decl.(*ast.GenDecl)
			if !ok || gen.Tok != token.TYPE {
				continue
			}
			for _, spec := range gen.Specs {
				ts, ok := spec.(*ast.TypeSpec)
				if !ok {
					continue
				}
				st, ok := ts.Type.(*ast.StructType)
				if !ok {
					continue
				}
				header, found := behaviourHeader(ts.Doc)
				if !found {
					header, found = behaviourHeader(gen.Doc)
				}
				if !found {
					continue
				}
				for _, opt := range strings.Fields(header) {
					if v, ok := strings.CutPrefix(opt, "sync="); ok {
						syncMode = v
					}
				}
				for _, f := range st.Fields.List {
					if f.Tag == nil || len(f.Names) == 0 {
						continue
					}
					rawTag, err := strconv.Unquote(f.Tag.Value)
					if err != nil {
						continue
					}
					udonTag, ok := reflect.StructTag(rawTag).Lookup("udon")
					if !ok {
						continue
					}
					goType := exprString(f.Type)
					for _, ident := range f.Names {
						fs, err := parseField(ident.Name, goType, udonTag)
						if err != nil {
							return "", nil, err
						}
						if strings.HasPrefix(goType, "udon.") {
							usesUdon = true
						}
						fields = append(fields, fs)
					}
				}
			}
		}
	}

	if len(fields) == 0 {
		return "", nil, nil
	}

	var b strings.Builder
	b.WriteString("// Code generated by wasdon Go language pack from //wasdon:behaviour. DO NOT EDIT.\n")
	fmt.Fprintf(&b, "package %s\n\n", pkgName)
	if usesUdon {
		b.WriteString("import \"wasdon/bindings/udon\"\n\n")
	}

	metaFields := map[string]any{}
	for _, f := range fields {
		metaFields[f.key] = f.meta
		rawGet := "_wasdon_get_" + f.key
		fmt.Fprintf(&b, "//go:wasmimport wasdon.field %s\n", f.key)
		fmt.Fprintf(&b, "func %s() %s\n\n", rawGet, f.wasmType)
		b.WriteString("//go:inline\n")
		if f.isBool {
			fmt.Fprintf(&b, "func Get%s() bool { return %s() != 0 }\n\n", f.goName, rawGet)
		} else if f.isHandle {
			fmt.Fprintf(&b, "func Get%s() %s { return %s(%s()) }\n\n", f.goName, f.goType, f.goType, rawGet)
		} else {
			fmt.Fprintf(&b, "func Get%s() %s { return %s() }\n\n", f.goName, f.goType, rawGet)
		}

		if f.setterName != "" {
			rawSet := "_wasdon_set_" + f.key
			fmt.Fprintf(&b, "//go:wasmimport wasdon.field %s\n", f.setterName)
			fmt.Fprintf(&b, "func %s(v %s)\n\n", rawSet, f.wasmType)
			b.WriteString("//go:inline\n")
			if f.isBool {
				fmt.Fprintf(&b, "func Set%s(v bool) {\n\tif v {\n\t\t%s(1)\n\t} else {\n\t\t%s(0)\n\t}\n}\n\n", f.goName, rawSet, rawSet)
			} else if f.isHandle {
				fmt.Fprintf(&b, "func Set%s(v %s) { %s(int32(v)) }\n\n", f.goName, f.goType, rawSet)
			} else {
				fmt.Fprintf(&b, "func Set%s(v %s) { %s(v) }\n\n", f.goName, f.goType, rawSet)
			}
		}
	}

	metadata := map[string]any{
		"version":   1,
		"behaviour": map[string]any{"syncMode": syncMode},
		"fields":    metaFields,
	}
	return b.String(), metadata, nil
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	defer out.Close()
	_, err = io.Copy(out, in)
	return err
}

func copyDir(src, dst string) error {
	return filepath.WalkDir(src, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		return copyFile(path, target)
	})
}

func stageProject(projectDir, outDir, genGo string) (string, error) {
	stage := filepath.Join(outDir, "_src")
	if err := os.RemoveAll(stage); err != nil {
		return "", err
	}
	if err := os.MkdirAll(stage, 0o755); err != nil {
		return "", err
	}
	entries, err := os.ReadDir(projectDir)
	if err != nil {
		return "", err
	}
	for _, e := range entries {
		name := e.Name()
		src := filepath.Join(projectDir, name)
		dst := filepath.Join(stage, name)
		if name == "bindings" && e.IsDir() {
			abs, err := filepath.Abs(src)
			if err != nil {
				return "", err
			}
			if err := os.Symlink(abs, dst); err != nil {
				if err := copyDir(abs, dst); err != nil {
					return "", err
				}
			}
		} else if !e.IsDir() {
			if err := copyFile(src, dst); err != nil {
				return "", err
			}
		} else if name != ".git" && name != ".wasdon" && name != "build" {
			if err := copyDir(src, dst); err != nil {
				return "", err
			}
		}
	}
	if err := os.WriteFile(filepath.Join(stage, "udon_fields_gen.go"), []byte(genGo), 0o644); err != nil {
		return "", err
	}
	return stage, nil
}

func buildEnv(goBin, wasmOpt string) []string {
	var prefixes []string
	var goRoot string
	if goBin != "" {
		resolved, err := filepath.EvalSymlinks(goBin)
		if err != nil {
			resolved = goBin
		}
		goDir := filepath.Dir(resolved)
		goRoot = filepath.Dir(goDir)
		prefixes = append(prefixes, goDir)
	}
	if wasmOpt != "" {
		resolved, err := filepath.EvalSymlinks(wasmOpt)
		if err != nil {
			resolved = wasmOpt
		}
		prefixes = append(prefixes, filepath.Dir(resolved))
	}

	env := os.Environ()
	out := make([]string, 0, len(env)+3)
	oldPath := ""
	for _, kv := range env {
		switch {
		case strings.HasPrefix(kv, "GOROOT="):
			if goRoot != "" {
				continue
			}
		case strings.HasPrefix(kv, "WASMOPT="):
			if wasmOpt != "" {
				continue
			}
		case strings.HasPrefix(kv, "PATH="):
			oldPath = strings.TrimPrefix(kv, "PATH=")
			continue
		}
		out = append(out, kv)
	}
	if goRoot != "" {
		out = append(out, "GOROOT="+goRoot)
	}
	if wasmOpt != "" {
		out = append(out, "WASMOPT="+wasmOpt)
	}
	pathParts := append(prefixes, oldPath)
	out = append(out, "PATH="+strings.Join(pathParts, string(os.PathListSeparator)))
	return out
}

func main() {
	projectDir := flag.String("project", "", "project directory")
	outDir := flag.String("out", "", "staging output directory")
	goBin := flag.String("go", "", "path to go executable")
	tinygoBin := flag.String("tinygo", "", "path to tinygo executable")
	wasmOpt := flag.String("wasm-opt", "", "path to wasm-opt executable")
	flag.Parse()

	if *projectDir == "" || *outDir == "" || *tinygoBin == "" {
		fmt.Fprintln(os.Stderr, "usage: build -project DIR -out DIR -go BIN -tinygo BIN -wasm-opt BIN -- <tinygo args>")
		os.Exit(2)
	}

	genGo, genMeta, err := scanProject(*projectDir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "wasdon go codegen: %v\n", err)
		os.Exit(1)
	}

	buildDir := *projectDir
	if genGo != "" {
		buildDir, err = stageProject(*projectDir, *outDir, genGo)
		if err != nil {
			fmt.Fprintf(os.Stderr, "wasdon go stage: %v\n", err)
			os.Exit(1)
		}
	}

	metaDst := filepath.Join(*outDir, "metadata.json")
	projectMeta := filepath.Join(*projectDir, "wasdon.meta.json")
	if _, err := os.Stat(projectMeta); err == nil {
		if err := copyFile(projectMeta, metaDst); err != nil {
			fmt.Fprintf(os.Stderr, "copy metadata: %v\n", err)
			os.Exit(1)
		}
	} else if genMeta != nil {
		raw, err := json.MarshalIndent(genMeta, "", "  ")
		if err != nil {
			fmt.Fprintf(os.Stderr, "encode metadata: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(metaDst, append(raw, '\n'), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "write metadata: %v\n", err)
			os.Exit(1)
		}
	} else {
		if err := os.WriteFile(metaDst, []byte("{\"version\": 1}\n"), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "write empty metadata: %v\n", err)
			os.Exit(1)
		}
	}

	cmd := exec.Command(*tinygoBin, flag.Args()...)
	cmd.Dir = buildDir
	cmd.Env = buildEnv(*goBin, *wasmOpt)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			os.Exit(exitErr.ExitCode())
		}
		fmt.Fprintf(os.Stderr, "tinygo: %v\n", err)
		os.Exit(1)
	}
}
