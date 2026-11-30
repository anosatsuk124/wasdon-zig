using Mono.Cecil;
using Mono.Cecil.Cil;

// Read the constant node names and port initializers in compiled registry tables.
// No method in the SDK is invoked, and no implementation text is exported.
internal static class CompiledRegistries {
    const string Registry = "VRC.Udon.Graph.NodeRegistries.BaseNodeRegistry";
    const string Port = "VRC.Udon.Graph.UdonNodeParameter";
    const string Definition = "VRC.Udon.Graph.UdonNodeDefinition";

    public static void Read(ModuleDefinition module, Action<string, IEnumerable<string>> add) {
        foreach (var type in module.GetTypes().Where(t => t.BaseType?.FullName == Registry)) {
            var initializer = type.Methods.SingleOrDefault(m => m.IsConstructor && m.IsStatic);
            if (initializer == null) continue;
            try { ReadTable(initializer, add); }
            catch (Exception error) { throw new InvalidDataException($"Unsupported table in {type.FullName}: {error.Message}", error); }
        }
    }

    static void ReadTable(MethodDefinition initializer, Action<string, IEnumerable<string>> add) {
        string? key = null;
        string[]? ports = null;
        string name = "", type = "", direction = "in";
        int portIndex = 0;
        foreach (var i in initializer.Body.Instructions) {
            var method = i.Operand as MethodReference;
            if (i.OpCode.Code == Code.Ldstr && i.Previous?.OpCode.Code is (Code.Ldloc or Code.Ldloc_S or Code.Ldloc_0 or Code.Ldloc_1 or Code.Ldloc_2 or Code.Ldloc_3) && i.Next?.OpCode.Code == Code.Ldstr &&
                i.Next.Next?.OpCode.Code == Code.Ldstr && i.Next.Next.Operand is string fullName && Equals(i.Operand, fullName)) {
                key = fullName;
            } else if (i.OpCode.Code == Code.Newarr && ((TypeReference)i.Operand).FullName == Port) {
                ports = new string[Integer(Previous(i))];
                portIndex = 0;
            } else if (i.OpCode.Code == Code.Newobj && method?.DeclaringType.FullName == Port) {
                name = type = "";
                direction = "in";
            } else if (i.OpCode.Code == Code.Stfld && i.Operand is FieldReference field && field.DeclaringType.FullName == Port) {
                switch (field.Name) {
                    case "name": name = Previous(i).OpCode.Code == Code.Ldnull ? "" : (string)Previous(i).Operand; break;
                    case "type":
                        type = Previous(i).OpCode.Code == Code.Ldnull ? "" : TypeName((TypeReference)Previous(Previous(i)).Operand);
                        break;
                    case "parameterType":
                        direction = Integer(Previous(i)) switch { 0 => "in", 1 => "out", 2 => "in_out", _ => throw new InvalidDataException("port direction") };
                        break;
                    default: throw new InvalidDataException(field.Name);
                }
            } else if (i.OpCode.Code == Code.Stelem_Ref && ports != null && portIndex < ports.Length) {
                ports[portIndex++] = $"{direction}:{name}:{type}";
            } else if (i.OpCode.Code == Code.Newobj && method?.DeclaringType.FullName == Definition) {
                if (key == null || ports == null || portIndex != ports.Length) throw new InvalidDataException("incomplete node");
                add(key, ports);
                key = null;
                ports = null;
            }
        }
    }

    static Instruction Previous(Instruction instruction) => instruction.Previous ?? throw new InvalidDataException("truncated initializer");

    static int Integer(Instruction i) => i.OpCode.Code switch {
        >= Code.Ldc_I4_0 and <= Code.Ldc_I4_8 => i.OpCode.Code - Code.Ldc_I4_0,
        Code.Ldc_I4 or Code.Ldc_I4_S => Convert.ToInt32(i.Operand),
        _ => throw new InvalidDataException("Expected constant integer")
    };

    static string TypeName(TypeReference type) => type switch {
        ArrayType array => TypeName(array.ElementType) + "Array",
        ByReferenceType reference => TypeName(reference.ElementType) + "Ref",
        GenericInstanceType generic => TypeName(generic.ElementType) + string.Concat(generic.GenericArguments.Select(TypeName)),
        _ => type.FullName.Split('`')[0].Replace(".", "").Replace("/", "")
    };
}
