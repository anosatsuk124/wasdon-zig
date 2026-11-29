// Package udon provides the Layer 2 typed bindings and Layer 3 idiomatic Udon
// library for Go (TinyGo) targeting VRChat Udon via Wasdon.
//
// All helpers in this file are allocation-free and lower directly to Udon
// EXTERN calls without pulling in Go formatting or reflection runtimes.
package udon

import (
	"unsafe"

	"wasdon/bindings/sys"
)

// UdonBehaviour is an alias for IUdonEventReceiver, unifying the Udon variable
// type (VRCUdonUdonBehaviour) with the extern receiver interface.
type UdonBehaviour = IUdonEventReceiver

// ------------------------------------------------------------------- strings

// Str creates an Udon System.String handle from a Go string's UTF-8 bytes.
//
//go:inline
func Str(s string) String {
	if len(s) == 0 {
		return String(sys.CopyString(0, 0))
	}
	return String(sys.CopyString(uint32(uintptr(unsafe.Pointer(unsafe.StringData(s)))), int32(len(s))))
}

// StrBytes creates an Udon System.String handle from a UTF-8 byte slice.
//
//go:inline
func StrBytes(b []byte) String {
	if len(b) == 0 {
		return String(sys.CopyString(0, 0))
	}
	return String(sys.CopyString(uint32(uintptr(unsafe.Pointer(unsafe.SliceData(b)))), int32(len(b))))
}

// Concat joins two Udon strings using System.String.Concat (one EXTERN).
//
//go:inline
func Concat(a, b String) String {
	return String_Concat_SystemString_SystemString(a, b)
}

// Concat3 joins three Udon strings.
//
//go:inline
func Concat3(a, b, c String) String {
	return Concat(Concat(a, b), c)
}

// Concat4 joins four Udon strings.
//
//go:inline
func Concat4(a, b, c, d String) String {
	return Concat(Concat(a, b), Concat(c, d))
}

// IsNullOrEmpty reports whether an Udon string is null or empty.
//
//go:inline
func IsNullOrEmpty(s String) bool {
	return String_IsNullOrEmpty(s)
}

// Int32String formats an int32 on the Udon side via System.Int32.ToString.
//
//go:inline
func Int32String(v int32) String {
	return Int32_ToString_void(v)
}

// Int64String formats an int64 on the Udon side via System.Int64.ToString.
//
//go:inline
func Int64String(v int64) String {
	return Int64_ToString_void(v)
}

// Float32String formats a float32 on the Udon side via System.Single.ToString.
//
//go:inline
func Float32String(v float32) String {
	return Single_ToString_void(v)
}

// Float64String formats a float64 on the Udon side via System.Double.ToString.
//
//go:inline
func Float64String(v float64) String {
	return Double_ToString_void(v)
}

// BoolString formats a bool on the Udon side via System.Boolean.ToString.
//
//go:inline
func BoolString(b bool) String {
	return Boolean_ToString_void(b)
}

// BoolToInt32 converts a bool to 0 or 1.
//
//go:inline
func BoolToInt32(b bool) int32 {
	if b {
		return 1
	}
	return 0
}

// ------------------------------------------------------------------- logging

// Log writes any Udon handle (including udon.String) to Unity's Debug.Log.
//
//go:inline
func Log[T ~int32](h T) {
	Debug_Log_SystemObject(SystemObject(h))
}

// LogStr writes a Go string literal or slice to Unity's Debug.Log.
//
//go:inline
func LogStr(s string) {
	Debug_Log_SystemObject(Str(s).AsObject())
}

// Warn writes any Udon handle to Unity's Debug.LogWarning.
//
//go:inline
func Warn[T ~int32](h T) {
	Debug_LogWarning_SystemObject(SystemObject(h))
}

// WarnStr writes a Go string to Unity's Debug.LogWarning.
//
//go:inline
func WarnStr(s string) {
	Debug_LogWarning_SystemObject(Str(s).AsObject())
}

// Error writes any Udon handle to Unity's Debug.LogError.
//
//go:inline
func Error[T ~int32](h T) {
	Debug_LogError_SystemObject(SystemObject(h))
}

// ErrorStr writes a Go string to Unity's Debug.LogError.
//
//go:inline
func ErrorStr(s string) {
	Debug_LogError_SystemObject(Str(s).AsObject())
}

// ---------------------------------------------------------------- networking

// LocalPlayer returns the local VRChat player handle.
//
//go:inline
func LocalPlayer() VRCPlayerApi {
	return Networking_Get_LocalPlayer()
}

// SetOwner transfers network ownership of obj to player.
//
//go:inline
func SetOwner(player VRCPlayerApi, obj GameObject) {
	Networking_SetOwner(player, obj)
}

// TakeOwnership transfers network ownership of obj to the local player.
//
//go:inline
func TakeOwnership(obj GameObject) {
	Networking_SetOwner(Networking_Get_LocalPlayer(), obj)
}

// IsOwner reports whether the local player owns obj.
//
//go:inline
func IsOwner(obj GameObject) bool {
	return Networking_IsOwner_UnityEngineGameObject(obj)
}

// RequestSerialization asks VRChat to sync this behaviour's synced fields.
//
//go:inline
func RequestSerialization(beh UdonBehaviour) {
	beh.RequestSerialization()
}

// SendCustomEvent invokes a custom event on target.
//
//go:inline
func SendCustomEvent(target UdonBehaviour, name string) {
	target.SendCustomEvent(Str(name))
}

// SendCustomNetworkEvent invokes a networked custom event on target.
//
//go:inline
func SendCustomNetworkEvent(target UdonBehaviour, networkTarget NetworkEventTarget, name string) {
	target.SendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString(networkTarget, Str(name))
}

// SetProgramVariable sets a named variable on another Udon behaviour.
//
//go:inline
func SetProgramVariable[T ~int32](target UdonBehaviour, name string, value T) {
	target.SetProgramVariable(Str(name), SystemObject(value))
}

// GetProgramVariable reads a named variable from another Udon behaviour.
//
//go:inline
func GetProgramVariable(target UdonBehaviour, name string) SystemObject {
	return target.GetProgramVariable(Str(name))
}

// -------------------------------------------------------------------- memory

// CopyToArray copies count bytes from WASM linear memory at ptr into dst at dstOffset.
//
//go:inline
func CopyToArray(mem ByteArray, ptr uintptr, dst ByteArray, dstOffset, count int32) {
	Buffer_BlockCopy(Cast[Array](mem), int32(ptr), Cast[Array](dst), dstOffset, count)
}

// CopyFromArray copies count bytes from src at srcOffset into WASM linear memory at ptr.
//
//go:inline
func CopyFromArray(src ByteArray, srcOffset int32, mem ByteArray, ptr uintptr, count int32) {
	Buffer_BlockCopy(Cast[Array](src), srcOffset, Cast[Array](mem), int32(ptr), count)
}

// CopySliceToArray copies a Go byte slice from linear memory into an Udon byte[].
//
//go:inline
func CopySliceToArray(mem ByteArray, src []byte, dst ByteArray, dstOffset int32) {
	if len(src) == 0 {
		return
	}
	CopyToArray(mem, uintptr(unsafe.Pointer(unsafe.SliceData(src))), dst, dstOffset, int32(len(src)))
}

// CopyArrayToSlice copies bytes from an Udon byte[] into a Go byte slice in linear memory.
//
//go:inline
func CopyArrayToSlice(src ByteArray, srcOffset int32, mem ByteArray, dst []byte) {
	if len(dst) == 0 {
		return
	}
	CopyFromArray(src, srcOffset, mem, uintptr(unsafe.Pointer(unsafe.SliceData(dst))), int32(len(dst)))
}

// --------------------------------------------------------------------- cells

// NewInt32Cell allocates a one-element int[] cell for C# ref/out int32 parameters.
//
//go:inline
func NewInt32Cell() Int32Array {
	return Int32Array_Ctor(1)
}

// NewInt64Cell allocates a one-element long[] cell for C# ref/out int64 parameters.
//
//go:inline
func NewInt64Cell() Int64Array {
	return Int64Array_Ctor(1)
}

// NewSingleCell allocates a one-element float[] cell for C# ref/out float32 parameters.
//
//go:inline
func NewSingleCell() SingleArray {
	return SingleArray_Ctor(1)
}

// NewDoubleCell allocates a one-element double[] cell for C# ref/out float64 parameters.
//
//go:inline
func NewDoubleCell() DoubleArray {
	return DoubleArray_Ctor(1)
}

// NewBooleanCell allocates a one-element bool[] cell for C# ref/out bool parameters.
//
//go:inline
func NewBooleanCell() BooleanArray {
	return BooleanArray_Ctor(1)
}

// NewStringCell allocates a one-element string[] cell for C# ref/out string parameters.
//
//go:inline
func NewStringCell() StringArray {
	return StringArray_Ctor(1)
}

// NewVector3Cell allocates a one-element Vector3[] cell for C# ref/out Vector3 parameters.
//
//go:inline
func NewVector3Cell() Vector3Array {
	return Vector3Array_Ctor(1)
}

// NewRaycastHitCell allocates a one-element RaycastHit[] cell for Physics.Raycast out hits.
//
//go:inline
func NewRaycastHitCell() RaycastHitArray {
	return RaycastHitArray_Ctor(1)
}

// --------------------------------------------------------------------- types

// TypeOf returns the System.Type handle of an existing Udon object handle.
//
//go:inline
func TypeOf[T ~int32](h T) Type {
	return SystemObject(h).GetType()
}

// TypeByName resolves a System.Type handle by its assembly-qualified or full .NET name.
//
//go:inline
func TypeByName(name string) Type {
	return Type_GetType_SystemString(Str(name))
}

// ---------------------------------------------------------------- math & time

// DeltaTime returns UnityEngine.Time.deltaTime.
//
//go:inline
func DeltaTime() float32 {
	return Time_Get_deltaTime()
}

// TimeNow returns UnityEngine.Time.time.
//
//go:inline
func TimeNow() float32 {
	return Time_Get_time()
}

// Sqrtf returns UnityEngine.Mathf.Sqrt(f).
//
//go:inline
func Sqrtf(f float32) float32 {
	return Mathf_Sqrt(f)
}

// RoundToInt returns UnityEngine.Mathf.RoundToInt(f).
//
//go:inline
func RoundToInt(f float32) int32 {
	return Mathf_RoundToInt(f)
}

// Sqrt returns System.Math.Sqrt(f).
//
//go:inline
func Sqrt(f float64) float64 {
	return Math_Sqrt(f)
}

// ToInt32 converts a float64 to int32 via System.Convert.ToInt32.
//
//go:inline
func ToInt32(f float64) int32 {
	return Convert_ToInt32_SystemDouble(f)
}

// DivRem computes quotient and remainder via System.Math.DivRem using an Int32 cell.
//
//go:inline
func DivRem(a, b int32) (int32, int32) {
	cell := NewInt32Cell()
	q := Math_DivRem_SystemInt32_SystemInt32_SystemInt32Ref(a, b, cell)
	return q, cell.Get(0)
}
