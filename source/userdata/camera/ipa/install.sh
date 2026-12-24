#!/bin/bash
# Install per-sensor soft-IPA tuning files for Meizu 20 (m2381).
# Without these libcamera falls back to uncalibrated.yaml and prints warnings.
set -e
DIR=/usr/share/libcamera/ipa/simple
mkdir -p "$DIR"
for s in s5kgn5sp s5kgd2sp03 s5k3p9sx s5k5e9yx04; do
cat > "$DIR/$s.yaml" <<'EOF'
# Meizu 20 (m2381) soft-IPA tuning for Samsung ISOCELL sensors.
# Black level is auto-estimated by the soft ISP from the raw histogram;
# AWB (grey-world) + Agc + Adjust are enabled with identity CCM baseline.
%YAML 1.1
---
version: 1
algorithms:
  - BlackLevel:
  - Awb:
  - Ccm:
      ccms:
        - ct: 6500
          ccm: [ 1, 0, 0,
                 0, 1, 0,
                 0, 0, 1 ]
  - Adjust:
  - Agc:
EOF
done
ls -l "$DIR"/*.yaml
