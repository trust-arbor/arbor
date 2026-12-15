# Probe-only fixture; not a production release.
import Config

config :arbor_kernel,
  common: [
    start_children: false,
    skill_embedding_module: nil,
    tool_catalog_enabled: true
  ],
  monitor: [
    start_children: false,
    channel_bridge_module: nil,
    signal_emission_enabled: false
  ]

config :arbor_signals,
  start_children: false,
  durable_sink_module: nil,
  relay_enabled: false,
  supervision_root: {:application, :arbor_kernel_runtime},
  supervision_path: [Arbor.Signals.Application]

# This isolated release needs the same signed stage-zero fixture as the
# assembled development host. The probe copies these canonical bytes into
# this config directory before Mix evaluates the release configuration.
config :arbor_kernel,
  kernel_runtime: [
    boot_profile: [
      manifest_bytes: File.read!(Path.join(__DIR__, "boot_profile_manifest.json")),
      signature_bytes: File.read!(Path.join(__DIR__, "boot_profile_signature.json")),
      trusted_signers: [
        %{
          "signer_id" => "installer.arbor",
          "key_id" => "37eb0623867f14c690e51a9e24c55fd98ae4b353a00cd3a37ec953330ddda395",
          "public_key" => "347f4f2c0221027fb01086e2d5b8ee0264ae43ddb99aea3dacf04ce0331f89b8"
        }
      ],
      expected_release_id: "arbor.platform.release.1",
      expected_profile_id: "safe_recovery",
      expected_revocation_input_id: "revocation.platform.1",
      expected_payload_digests: [
        %{
          "id" => "payload.kernel",
          "sha256" => "1111111111111111111111111111111111111111111111111111111111111111"
        },
        %{
          "id" => "payload.kernel_runtime",
          "sha256" => "2222222222222222222222222222222222222222222222222222222222222222"
        }
      ],
      min_boot_epoch: 1,
      revoked_signer_key_ids: [],
      revoked_platform_key_ids: []
    ]
  ]
