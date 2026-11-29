// Hand-written Wasdon Udon Library for Embedded Swift (Layer 3).
//
// Zero-allocation, always-inlined wrappers over the generated Layer 2 typed
// bindings and Layer 1 raw imports. Never stores Udon handles in linear memory.

/// Unified handle type for UdonBehaviour fields (`VRCUdonUdonBehaviour`) and
/// `IUdonEventReceiver` externs (`VRCUdonCommonInterfacesIUdonEventReceiver`).
typealias UdonBehaviour = IUdonEventReceiver

// MARK: - Core Udon namespace (strings, logging, networking, memory, types, math/time)

enum Udon {
    // MARK: Strings

    /// Create an Udon `SystemString` handle from a compile-time `StaticString`.
    @inline(__always)
    static func str(_ text: StaticString) -> SystemString {
        let ptr = Int32(Int(bitPattern: text.utf8Start))
        let len = Int32(text.utf8CodeUnitCount)
        return SystemString(rawHandle: udonStaticStringCopy(ptr, len))
    }

    /// Create an Udon `SystemString` handle from UTF-8 bytes in linear memory.
    @inline(__always)
    static func str(_ ptr: UnsafePointer<UInt8>, count: Int32) -> SystemString {
        let addr = Int32(Int(bitPattern: ptr))
        return SystemString(rawHandle: udonStaticStringCopy(addr, count))
    }

    /// Concatenate two Udon strings.
    @inline(__always)
    static func concat(_ a: SystemString, _ b: SystemString) -> SystemString {
        SystemString.concat_SystemString_SystemString(a, b)
    }

    /// Concatenate three Udon strings.
    @inline(__always)
    static func concat(_ a: SystemString, _ b: SystemString, _ c: SystemString) -> SystemString {
        SystemString.concat_SystemString_SystemString_SystemString(a, b, c)
    }

    /// Concatenate four Udon strings.
    @inline(__always)
    static func concat(
        _ a: SystemString,
        _ b: SystemString,
        _ c: SystemString,
        _ d: SystemString
    ) -> SystemString {
        SystemString.concat_SystemString_SystemString_SystemString_SystemString(a, b, c, d)
    }

    // MARK: Logging

    /// Log a string literal to the Unity / Udon console (`[info] ...`).
    @inline(__always)
    static func log(_ text: StaticString) {
        Debug.log_SystemObject(str(text).asObject())
    }

    /// Log any Udon handle (e.g. `SystemString`, `GameObject`, `SystemObject`).
    @inline(__always)
    static func log<T: UdonHandle>(_ value: T) {
        Debug.log_SystemObject(value.asObject())
    }

    /// Log a warning string literal.
    @inline(__always)
    static func warn(_ text: StaticString) {
        Debug.logWarning_SystemObject(str(text).asObject())
    }

    /// Log a warning for any Udon handle.
    @inline(__always)
    static func warn<T: UdonHandle>(_ value: T) {
        Debug.logWarning_SystemObject(value.asObject())
    }

    /// Log an error string literal.
    @inline(__always)
    static func error(_ text: StaticString) {
        Debug.logError_SystemObject(str(text).asObject())
    }

    /// Log an error for any Udon handle.
    @inline(__always)
    static func error<T: UdonHandle>(_ value: T) {
        Debug.logError_SystemObject(value.asObject())
    }

    // MARK: Networking

    /// The local `VRCPlayerApi`.
    @inline(__always)
    static func localPlayer() -> VRCPlayerApi {
        Networking.get_LocalPlayer()
    }

    /// Transfer ownership of `gameObject` to the local player.
    @inline(__always)
    static func takeOwnership(_ gameObject: GameObject) {
        Networking.setOwner(Networking.get_LocalPlayer(), gameObject)
    }

    /// Returns `true` if the local player owns `gameObject`.
    @inline(__always)
    static func isOwner(_ gameObject: GameObject) -> Bool {
        Networking.isOwner_UnityEngineGameObject(gameObject)
    }

    /// Request manual sync serialization on `behaviour`.
    @inline(__always)
    static func requestSerialization(_ behaviour: UdonBehaviour) {
        behaviour.requestSerialization()
    }

    /// Invoke a custom event by name on `target`.
    @inline(__always)
    static func sendCustomEvent(_ target: UdonBehaviour, _ name: StaticString) {
        target.sendCustomEvent(str(name))
    }

    /// Invoke a custom event by `SystemString` name on `target`.
    @inline(__always)
    static func sendCustomEvent(_ target: UdonBehaviour, _ name: SystemString) {
        target.sendCustomEvent(name)
    }

    /// Send a networked custom event on `target`.
    @inline(__always)
    static func sendCustomNetworkEvent(
        _ target: UdonBehaviour,
        _ recipient: NetworkEventTarget,
        _ name: StaticString
    ) {
        target.sendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString(
            recipient,
            str(name)
        )
    }

    /// Set a program variable on `target`.
    @inline(__always)
    static func setProgramVariable<T: UdonHandle>(
        _ target: UdonBehaviour,
        _ name: StaticString,
        _ value: T
    ) {
        target.setProgramVariable(str(name), value.asObject())
    }

    /// Get a program variable from `target`.
    @inline(__always)
    static func getProgramVariable(_ target: UdonBehaviour, _ name: StaticString) -> SystemObject {
        target.getProgramVariable(str(name))
    }

    // MARK: Linear memory <-> Udon byte[]

    /// Copy `count` bytes from WASM linear memory at `ptr` into an Udon `ByteArray` at `offset`.
    @inline(__always)
    static func copyToArray(
        memory: ByteArray,
        from ptr: UnsafeRawPointer,
        count: Int32,
        into dst: ByteArray,
        offset: Int32 = 0
    ) {
        let addr = Int32(Int(bitPattern: ptr))
        Buffer.blockCopy(memory.cast(to: SystemArray.self), addr, dst.cast(to: SystemArray.self), offset, count)
    }

    /// Copy `count` bytes from an Udon `ByteArray` at `offset` into WASM linear memory at `ptr`.
    @inline(__always)
    static func copyFromArray(
        memory: ByteArray,
        from src: ByteArray,
        offset: Int32 = 0,
        into ptr: UnsafeMutableRawPointer,
        count: Int32
    ) {
        let addr = Int32(Int(bitPattern: ptr))
        Buffer.blockCopy(src.cast(to: SystemArray.self), offset, memory.cast(to: SystemArray.self), addr, count)
    }

    // MARK: Runtime types (for generic extern ports)

    /// Get the runtime `SystemType` of an Udon handle.
    @inline(__always)
    static func typeOf<T: UdonHandle>(_ handle: T) -> SystemType {
        handle.asObject().getType()
    }

    /// Look up a `SystemType` by assembly-qualified name.
    @inline(__always)
    static func typeNamed(_ name: StaticString) -> SystemType {
        SystemType.getType_SystemString(str(name))
    }

    // MARK: Time & Math convenience wrappers

    /// `UnityEngine.Time.deltaTime`
    @inline(__always)
    static func deltaTime() -> Float {
        Time.get_deltaTime()
    }

    /// `UnityEngine.Time.time`
    @inline(__always)
    static func time() -> Float {
        Time.get_time()
    }

    /// `UnityEngine.Mathf.Sqrt`
    @inline(__always)
    static func sqrt(_ x: Float) -> Float {
        Mathf.sqrt(x)
    }

    /// `UnityEngine.Mathf.RoundToInt`
    @inline(__always)
    static func roundToInt(_ x: Float) -> Int32 {
        Mathf.roundToInt(x)
    }

    /// `System.Math.Sqrt`
    @inline(__always)
    static func sqrt(_ x: Double) -> Double {
        Math.sqrt(x)
    }

    /// `System.Convert.ToInt32(double)`
    @inline(__always)
    static func toInt32(_ x: Double) -> Int32 {
        Convert.toInt32_SystemDouble(x)
    }

    /// `System.Math.DivRem(int, int, out int)` using a `Cell<Int32>`.
    @inline(__always)
    static func divRem(_ a: Int32, _ b: Int32, remainder: Cell<Int32>) -> Int32 {
        Math.divRem_SystemInt32_SystemInt32_SystemInt32Ref(a, b, remainder)
    }
}

// MARK: - SystemString conveniences

extension SystemString {
    /// Concatenate two Udon strings using `+`.
    @inline(__always)
    static func + (lhs: SystemString, rhs: SystemString) -> SystemString {
        SystemString.concat_SystemString_SystemString(lhs, rhs)
    }

    /// Character length (`System.String.Length`).
    @inline(__always)
    var length: Int32 {
        get_Length()
    }

    /// `System.String.IsNullOrEmpty(self)`.
    @inline(__always)
    var isNullOrEmpty: Bool {
        SystemString.isNullOrEmpty(self)
    }
}

// MARK: - Scalar -> SystemString via Udon ToString

extension Int32 {
    @inline(__always)
    func toUdonString() -> SystemString {
        Int32Ops.toString_void(self)
    }
}

extension Int64 {
    @inline(__always)
    func toUdonString() -> SystemString {
        Int64Ops.toString_void(self)
    }
}

extension Float {
    @inline(__always)
    func toUdonString() -> SystemString {
        SingleOps.toString_void(self)
    }
}

extension Double {
    @inline(__always)
    func toUdonString() -> SystemString {
        DoubleOps.toString_void(self)
    }
}

extension Bool {
    @inline(__always)
    func toUdonString() -> SystemString {
        BooleanOps.toString_void(self)
    }
}

// MARK: - UdonBehaviour conveniences

extension UdonBehaviour {
    @inline(__always)
    func sendCustomEvent(_ name: StaticString) {
        sendCustomEvent(Udon.str(name))
    }

    @inline(__always)
    func setProgramVariable<T: UdonHandle>(_ name: StaticString, _ value: T) {
        setProgramVariable(Udon.str(name), value.asObject())
    }

    @inline(__always)
    func getProgramVariable(_ name: StaticString) -> SystemObject {
        getProgramVariable(Udon.str(name))
    }
}

// MARK: - Cells (ref / out one-element Udon arrays)

extension Cell where Element == Int32 {
    /// Allocate a one-element `Int32Array` cell.
    @inline(__always)
    static func make() -> Cell<Int32> {
        Int32Array.ctor(1).cast(to: Cell<Int32>.self)
    }

    /// Read or write element 0 of the cell.
    @inline(__always)
    var value: Int32 {
        get { cast(to: Int32Array.self).get(0) }
        nonmutating set { cast(to: Int32Array.self).set(0, newValue) }
    }
}

extension Cell where Element == Int64 {
    @inline(__always)
    static func make() -> Cell<Int64> {
        Int64Array.ctor(1).cast(to: Cell<Int64>.self)
    }

    @inline(__always)
    var value: Int64 {
        get { cast(to: Int64Array.self).get(0) }
        nonmutating set { cast(to: Int64Array.self).set(0, newValue) }
    }
}

extension Cell where Element == Float {
    @inline(__always)
    static func make() -> Cell<Float> {
        SingleArray.ctor(1).cast(to: Cell<Float>.self)
    }

    @inline(__always)
    var value: Float {
        get { cast(to: SingleArray.self).get(0) }
        nonmutating set { cast(to: SingleArray.self).set(0, newValue) }
    }
}

extension Cell where Element == Double {
    @inline(__always)
    static func make() -> Cell<Double> {
        DoubleArray.ctor(1).cast(to: Cell<Double>.self)
    }

    @inline(__always)
    var value: Double {
        get { cast(to: DoubleArray.self).get(0) }
        nonmutating set { cast(to: DoubleArray.self).set(0, newValue) }
    }
}

extension Cell where Element == Bool {
    @inline(__always)
    static func make() -> Cell<Bool> {
        BooleanArray.ctor(1).cast(to: Cell<Bool>.self)
    }

    @inline(__always)
    var value: Bool {
        get { cast(to: BooleanArray.self).get(0) }
        nonmutating set { cast(to: BooleanArray.self).set(0, newValue) }
    }
}

extension Cell where Element == Vector3 {
    @inline(__always)
    static func make() -> Cell<Vector3> {
        Vector3Array.ctor(1).cast(to: Cell<Vector3>.self)
    }

    @inline(__always)
    var value: Vector3 {
        get { cast(to: Vector3Array.self).get(0) }
        nonmutating set { cast(to: Vector3Array.self).set(0, newValue) }
    }
}

extension Cell where Element == RaycastHit {
    @inline(__always)
    static func make() -> Cell<RaycastHit> {
        RaycastHitArray.ctor(1).cast(to: Cell<RaycastHit>.self)
    }

    @inline(__always)
    var value: RaycastHit {
        get { cast(to: RaycastHitArray.self).get(0) }
        nonmutating set { cast(to: RaycastHitArray.self).set(0, newValue) }
    }
}

// MARK: - Zero-cost typed field wrappers (for manual field declarations)

/// Typed read-write `Int32` Udon field backed by `wasdon.field` imports.
struct UdonIntField {
    let rawGet: @convention(c) () -> Int32
    let rawSet: @convention(c) (Int32) -> Void

    @inline(__always)
    var value: Int32 {
        get { rawGet() }
        nonmutating set { rawSet(newValue) }
    }
}

/// Typed read-write `Bool` Udon field backed by `wasdon.field` imports.
struct UdonBoolField {
    let rawGet: @convention(c) () -> Int32
    let rawSet: @convention(c) (Int32) -> Void

    @inline(__always)
    var value: Bool {
        get { rawGet() != 0 }
        nonmutating set { rawSet(newValue ? 1 : 0) }
    }
}

/// Typed read-write `Float` Udon field backed by `wasdon.field` imports.
struct UdonFloatField {
    let rawGet: @convention(c) () -> Float
    let rawSet: @convention(c) (Float) -> Void

    @inline(__always)
    var value: Float {
        get { rawGet() }
        nonmutating set { rawSet(newValue) }
    }
}

/// Typed read-write handle Udon field backed by `wasdon.field` imports.
struct UdonHandleField<T: UdonHandle> {
    let rawGet: @convention(c) () -> Int32
    let rawSet: @convention(c) (Int32) -> Void

    @inline(__always)
    var value: T {
        get { T(rawHandle: rawGet()) }
        nonmutating set { rawSet(newValue.rawHandle) }
    }
}

/// Typed read-only handle Udon field backed by a `wasdon.field` getter import.
struct UdonReadOnlyHandleField<T: UdonHandle> {
    let rawGet: @convention(c) () -> Int32

    @inline(__always)
    var value: T {
        T(rawHandle: rawGet())
    }
}
