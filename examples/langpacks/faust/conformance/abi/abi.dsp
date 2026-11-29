declare name "wasdon_abi_dsp";
declare description "Faust DSP invoking Udon Mathf.Sqrt via ffunction for the ABI test";

udonSqrt = ffunction(float udonSqrt(float), "udon_faust.h", "");

process = udonSqrt;
