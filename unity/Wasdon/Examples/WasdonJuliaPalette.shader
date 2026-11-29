// Colours a Julia gallery lane. The texture is R8: each texel is the escape
// iteration count a program wrote, uploaded unchanged with
// Texture2D.LoadRawTextureData, so a lane costs two externs per frame
// instead of a palette lookup per pixel in Udon.
Shader "Wasdon/Julia Palette"
{
    Properties
    {
        [PerRendererData] _MainTex ("Iterations (R8)", 2D) = "white" {}
        _MaxIter ("Max iterations", Float) = 96
        _Color ("Tint", Color) = (1, 1, 1, 1)
    }
    SubShader
    {
        Tags { "Queue" = "Transparent" "IgnoreProjector" = "True" "RenderType" = "Transparent" "PreviewType" = "Plane" "CanUseSpriteAtlas" = "True" }
        Cull Off
        Lighting Off
        ZWrite Off
        ZTest [unity_GUIZTestMode]
        Blend SrcAlpha OneMinusSrcAlpha

        Pass
        {
            CGPROGRAM
            #pragma vertex vert
            #pragma fragment frag
            #include "UnityCG.cginc"

            sampler2D _MainTex;
            float _MaxIter;
            fixed4 _Color;

            struct appdata
            {
                float4 vertex : POSITION;
                float2 uv : TEXCOORD0;
                fixed4 color : COLOR;
                UNITY_VERTEX_INPUT_INSTANCE_ID
            };

            struct v2f
            {
                float4 pos : SV_POSITION;
                float2 uv : TEXCOORD0;
                fixed4 color : COLOR;
                UNITY_VERTEX_OUTPUT_STEREO
            };

            v2f vert(appdata v)
            {
                v2f o;
                UNITY_SETUP_INSTANCE_ID(v);
                UNITY_INITIALIZE_VERTEX_OUTPUT_STEREO(o);
                o.pos = UnityObjectToClipPos(v.vertex);
                o.uv = v.uv;
                o.color = v.color * _Color;
                return o;
            }

            fixed4 frag(v2f i) : SV_Target
            {
                float n = floor(tex2D(_MainTex, i.uv).r * 255.0 + 0.5);
                float limit = max(_MaxIter, 1.0);
                float3 rgb;
                if (n >= limit)
                {
                    rgb = float3(0.02, 0.03, 0.06);
                }
                else
                {
                    float t = sqrt(n / limit);
                    rgb = 0.5 + 0.5 * cos(6.2831853 * (t * float3(1.0, 1.0, 1.0) + float3(0.55, 0.65, 0.80)));
                    rgb *= 0.25 + 0.75 * smoothstep(0.0, 0.18, t);
                }
                return fixed4(rgb, 1.0) * i.color;
            }
            ENDCG
        }
    }
}
