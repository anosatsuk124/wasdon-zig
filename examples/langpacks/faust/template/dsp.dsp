declare name "wasdon_switch_dsp";
declare description "Example Faust DSP for the Wasdon starter template";

// Reach an Udon extern directly from Faust via ffunction:
udonSin = ffunction(float udonSin(float), "udon_faust.h", "");

// Simple 440 Hz gated tone using Udon's Mathf.Sin, scaled by gate input [0..1].
phase = (+(440.0 / 48000.0) ~ ma.frac)
with {
    ma = environment {
        frac(x) = x - floor(x);
    };
};

process(gate) = gate * 0.25 * udonSin(6.2831853 * phase);
