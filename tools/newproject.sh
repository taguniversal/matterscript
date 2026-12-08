#!/bin/bash

set -euo pipefail

# ------------------------------------------------------------------
# Argument parsing
# ------------------------------------------------------------------
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <TAG-XXX> <example-NN>"
    echo "Example: $0 TAG-142 example-12.3"
    exit 1
fi

TAG="$1"
EXAMPLE="$2"

# ------------------------------------------------------------------
# Path setup
# ------------------------------------------------------------------
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${ROOT_DIR}/examples/docs/${TAG}"
ARCHIVE_DIR="${ROOT_DIR}/projects"
FOSSIL_FILE="${ARCHIVE_DIR}/${TAG}.fossil"
WORK_DIR="${ARCHIVE_DIR}/${TAG}_work"

# ------------------------------------------------------------------
# Pre-flight checks
# ------------------------------------------------------------------
if [ ! -d "${ROOT_DIR}/examples/docs" ]; then
    echo "Error: examples/docs/ not found. Are you running this from the MatterScript root?"
    exit 1
fi

if [ -f "${FOSSIL_FILE}" ]; then
    echo "Error: ${FOSSIL_FILE} already exists."
    exit 1
fi

# ------------------------------------------------------------------
# 1. Ensure the source directory exists
# ------------------------------------------------------------------
if [ ! -d "${SRC_DIR}" ]; then
    mkdir -p "${SRC_DIR}"
    echo "Created source directory: ${SRC_DIR}"
else
    echo "Source directory already exists, leaving it alone: ${SRC_DIR}"
fi

# ------------------------------------------------------------------
# 2. Initialize Fossil repository (with project name set)
# ------------------------------------------------------------------
mkdir -p "${ARCHIVE_DIR}"
fossil init --project-name "${TAG}" "${FOSSIL_FILE}"
echo "Initialized Fossil archive: ${FOSSIL_FILE}"

# Create the initial Home page. It MUST match the project name (${TAG}).
fossil wiki create "${TAG}" -mimetype text/x-markdown -R "${FOSSIL_FILE}" << WIKI
# ${TAG}: ${EXAMPLE}

This is the self-contained project archive for \`${TAG}\` .

## Artifacts

- **IPL Source:** \`${EXAMPLE}.ms.ipl\`
- **Test Vectors:** \`${EXAMPLE}.tb.vec\`
- **Generated VHDL:** \`vhdl/${EXAMPLE}.vhd\`
- **Generated Testbench:** \`vhdl/${EXAMPLE}_tb.vhd\`
- **Schematic/Topology:** \`docs/${EXAMPLE}.svg\`

## Usage

- To simulate the checked-in VHDL, run \`scripts/simulate.sh\`.
- To flash to hardware, run \`scripts/flash.sh\`.
- To modify the design, edit \`${EXAMPLE}.ms.ipl\` and run \`scripts/regenerate.sh\` (requires the MatterScript compiler).
WIKI
echo "Initialized Home wiki page named: ${TAG}"

# ------------------------------------------------------------------
# 3. Populate the archive skeleton
# ------------------------------------------------------------------
mkdir -p "${WORK_DIR}"
cd "${WORK_DIR}"
fossil open "${FOSSIL_FILE}"

# Create directories
mkdir -p vhdl docs scripts

# Create placeholder files
touch "README.md"
touch "${EXAMPLE}.ms.ipl"
touch "${EXAMPLE}.tb.vec"
touch "vhdl/${EXAMPLE}.vhd"
touch "vhdl/${EXAMPLE}_tb.vhd"
touch "docs/${EXAMPLE}.html"
touch "docs/${EXAMPLE}.svg"
touch "scripts/regenerate.sh"
touch "scripts/simulate.sh"
touch "scripts/flash.sh"
touch "PROVENANCE.md"

# Make scripts executable
chmod +x scripts/*.sh

# Add default .fossil-settings to prevent line-ending churn
mkdir -p .fossil-settings
printf '*.ipl\n*.vec\n*.vhd\n*.md\n' > .fossil-settings/crnl-glob

# ------------------------------------------------------------------
# 4. Initial commit of the file tree
# ------------------------------------------------------------------
fossil add .
fossil commit -m "Initial skeleton for ${TAG} (${EXAMPLE})"
fossil close

# ------------------------------------------------------------------
# 5. Clean up temp work dir
# ------------------------------------------------------------------
cd "${ROOT_DIR}"
rm -rf "${WORK_DIR}"

echo ""
echo "Successfully created ${TAG} project structure."
echo "  Source (git):   ${SRC_DIR}"
echo "  Archive (fossil): ${FOSSIL_FILE}"
echo ""
echo "To view the project:"
echo "  fossil ui ${FOSSIL_FILE}"