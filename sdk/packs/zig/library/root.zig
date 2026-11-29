pub const sys = @import("sys.zig");
pub const types = @import("typed.zig");

const declarations = @import("behaviour.zig");
pub const Behaviour = declarations.Behaviour;
pub const Field = declarations.Field;
pub const Self = types.VRCUdonCommonInterfacesIUdonEventReceiver;
pub const GameObject = types.UnityEngineGameObject;
pub const Transform = types.UnityEngineTransform;
pub const String = types.SystemString;
pub const ByteArray = types.SystemByteArray;
pub const Mathf = types.UnityEngineMathf;
pub const deltaTime = types.UnityEngineTime.get_deltaTime;

/// Copy UTF-8 bytes into a managed string.
pub inline fn str(text: []const u8) String {
    return String.fromRaw(sys.copyString(text.ptr, text.len));
}
pub const concat = String.concat_SystemString_SystemString;
pub const intString = types.SystemInt32.toString_void;
pub const floatString = types.SystemSingle.toString_void;

inline fn object(x: anytype) types.SystemObject {
    if (@typeInfo(@TypeOf(x)) == .@"enum") return x.asObject();
    return str(x).asObject();
}
/// Log UTF-8 text or any managed handle at the selected severity.
pub inline fn log(x: anytype) void {
    types.UnityEngineDebug.log_SystemObject(object(x));
}
pub inline fn warn(x: anytype) void {
    types.UnityEngineDebug.logWarning_SystemObject(object(x));
}
pub inline fn err(x: anytype) void {
    types.UnityEngineDebug.logError_SystemObject(object(x));
}

/// Claim the GameObject for the local player before changing synced fields.
pub inline fn takeOwnership(go: GameObject) void {
    types.VRCSDKBaseNetworking.setOwner(types.VRCSDKBaseNetworking.get_LocalPlayer(), go);
}
pub const isOwner = types.VRCSDKBaseNetworking.isOwner_UnityEngineGameObject;
pub const requestSerialization = Self.requestSerialization;
pub const sendCustomEvent = Self.sendCustomEvent;
pub const sendCustomNetworkEvent = Self.sendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString;
pub const setProgramVariable = Self.setProgramVariable;
pub const getProgramVariable = Self.getProgramVariable;

/// Managed type handle suitable for a generic extern's hidden type parameter.
pub inline fn typeOf(x: anytype) types.SystemType {
    return x.asObject().getType();
}

/// Declare a field named memory with this spec to expose the module's byte array.
pub const memoryField = Field{ .T = ByteArray, .udon_name = "__G__memory" };
pub inline fn memory(comptime B: type) ByteArray {
    return B.field("memory").get();
}
pub inline fn copyToArray(comptime B: type, bytes: []const u8, target: ByteArray, offset: i32) void {
    types.SystemBuffer.blockCopy(memory(B).cast(types.SystemArray), @bitCast(@intFromPtr(bytes.ptr)), target.cast(types.SystemArray), offset, @intCast(bytes.len));
}
pub inline fn copyFromArray(comptime B: type, bytes: []u8, source: ByteArray, offset: i32) void {
    types.SystemBuffer.blockCopy(source.cast(types.SystemArray), offset, memory(B).cast(types.SystemArray), @bitCast(@intFromPtr(bytes.ptr)), @intCast(bytes.len));
}

/// A managed one-element array for a ref/out parameter. Keep it in a local.
pub fn Cell(comptime T: type) type {
    const Array = @field(types, declarations.typeName(T) ++ "Array");
    return struct {
        array: Array,
        pub inline fn init() @This() {
            return .{ .array = Array.ctor(1) };
        }
        pub inline fn get(self: @This()) T {
            return self.array.get(0);
        }
        pub inline fn set(self: @This(), v: T) void {
            self.array.set(0, v);
        }
    };
}
