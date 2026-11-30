using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;

// Some packages ship registry tables as source. Accept literal declarations and
// reject computed definitions, so a change of format cannot truncate an export.
internal static class SourceRegistries {
    public static void Read(string source, string path, Action<string, IEnumerable<string>> add) {
        if (!source.Contains("BaseNodeRegistry", StringComparison.Ordinal)) return;
        var root = CSharpSyntaxTree.ParseText(source, new CSharpParseOptions(preprocessorSymbols: new[] { "UNITY_EDITOR" })).GetRoot();
        var tables = root.DescendantNodes().OfType<ClassDeclarationSyntax>().Where(c =>
            c.BaseList?.Types.Any(b => b.Type.GetLastToken().ValueText == "BaseNodeRegistry") == true);
        foreach (var table in tables) {
            try {
                if (table.ContainsDiagnostics) throw new InvalidDataException("invalid registry syntax");
                var fields = table.Members.OfType<FieldDeclarationSyntax>().Where(f =>
                    f.Declaration.Type.DescendantNodesAndSelf().OfType<GenericNameSyntax>().Any(g =>
                        g.Identifier.ValueText == "Dictionary" &&
                        g.TypeArgumentList.Arguments.Last().GetLastToken().ValueText == "UdonNodeDefinition"));
                var variables = fields.SelectMany(f => f.Declaration.Variables).ToArray();
                if (variables.Length == 0) throw new InvalidDataException("missing node table");
                foreach (var variable in variables) {
                    // Reading the field through the registry property is expected. A table
                    // mutated by executable code needs a different reader.
                    if (table.DescendantNodes().OfType<IdentifierNameSyntax>().Any(id =>
                            id.Identifier.ValueText == variable.Identifier.ValueText &&
                            id.Parent is not ArrowExpressionClauseSyntax))
                        throw new InvalidDataException("expected a declarative node table");
                    var entries = (variable.Initializer?.Value as BaseObjectCreationExpressionSyntax)?.Initializer
                        ?? throw new InvalidDataException("expected a dictionary initializer");
                    foreach (var entry in entries.Expressions) {
                        if (entry is not InitializerExpressionSyntax pair || pair.Expressions.Count != 2 ||
                            pair.Expressions[1] is not ObjectCreationExpressionSyntax node ||
                            node.Type.GetLastToken().ValueText != "UdonNodeDefinition")
                            throw new InvalidDataException("expected a node declaration");
                        if (node.ArgumentList is not { Arguments.Count: >= 4 } arguments)
                            throw new InvalidDataException("expected a node name and ports");
                        var args = arguments.Arguments;
                        var name = Literal(args[1].Expression);
                        if (Literal(pair.Expressions[0]) != name) throw new InvalidDataException("inconsistent node name");
                        var ports = args[3].Expression switch {
                            ImplicitArrayCreationExpressionSyntax a => a.Initializer,
                            ArrayCreationExpressionSyntax a => a.Initializer,
                            _ => null
                        } ?? throw new InvalidDataException("expected a port array initializer");
                        add(name, ports.Expressions.Select(ReadPort));
                    }
                }
            } catch (Exception e) { throw new InvalidDataException($"Unsupported registry in {path} ({table.Identifier}): {e.Message}", e); }
        }
    }

    static string Literal(ExpressionSyntax value) => value is LiteralExpressionSyntax literal &&
        literal.IsKind(SyntaxKind.StringLiteralExpression) ? literal.Token.ValueText : throw new InvalidDataException("expected a string literal");

    // Without a C# compilation context only fully qualified names can be resolved.
    static string TypeName(TypeSyntax type) => type switch {
        QualifiedNameSyntax q when q.Right is IdentifierNameSyntax id => Qualifier(q.Left) + id.Identifier.ValueText,
        ArrayTypeSyntax array => TypeName(array.ElementType) + string.Concat(array.RankSpecifiers.Select(_ => "Array")),
        _ => throw new InvalidDataException($"unsupported port type {type}; expected a fully qualified type")
    };

    static string Qualifier(NameSyntax name) => name switch {
        IdentifierNameSyntax id => id.Identifier.ValueText,
        QualifiedNameSyntax nested => TypeName(nested),
        AliasQualifiedNameSyntax alias when alias.Alias.Identifier.ValueText == "global" => alias.Name.Identifier.ValueText,
        _ => throw new InvalidDataException($"unsupported namespace {name}")
    };

    static string ReadPort(ExpressionSyntax expression) {
        if (expression is not ObjectCreationExpressionSyntax port || port.Type.GetLastToken().ValueText != "UdonNodeParameter" ||
            port.Initializer == null) throw new InvalidDataException("expected a port declaration");
        string direction = "in", name = "", type = "";
        foreach (var value in port.Initializer.Expressions.Cast<AssignmentExpressionSyntax>()) {
            switch (value.Left.ToString()) {
                case "name": name = value.Right.IsKind(SyntaxKind.NullLiteralExpression) ? "" : Literal(value.Right); break;
                case "type":
                    if (value.Right.IsKind(SyntaxKind.NullLiteralExpression)) break;
                    if (value.Right is not TypeOfExpressionSyntax t)
                        throw new InvalidDataException("expected a qualified typeof expression");
                    type = TypeName(t.Type);
                    break;
                case "parameterType":
                    direction = value.Right.GetLastToken().ValueText switch {
                        "IN" => "in", "OUT" => "out", "IN_OUT" => "in_out", _ => throw new InvalidDataException("port direction")
                    };
                    break;
                default: throw new InvalidDataException(value.Left.ToString());
            }
        }
        return $"{direction}:{name}:{type}";
    }
}
