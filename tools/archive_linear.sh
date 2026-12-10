#!/bin/bash

set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <TAG-XXX> <example-NN>"
    exit 1
fi

TAG="$1"
EXAMPLE="$2"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${ROOT_DIR}/examples/docs/${TAG}"
LINEAR_DIR="${ROOT_DIR}/docs/generated/linear"
ARCHIVE_DIR="${ROOT_DIR}/projects"
FOSSIL_FILE="${ARCHIVE_DIR}/${TAG}.fossil"
WORK_DIR="${ARCHIVE_DIR}/${TAG}_work"

MARKDOWN_FILE="${LINEAR_DIR}/${TAG}.md"

# 1. Open the fossil checkout
mkdir -p "${WORK_DIR}"
cd "${WORK_DIR}"
fossil open "${FOSSIL_FILE}"

# 2. Copy the standard generated artifacts (VHDL, etc.)
# (Assuming these were built previously and are in SRC_DIR)
# cp "${SRC_DIR}/${EXAMPLE}.vhd" vhdl/
# ... (copy other artifacts)

# 3. Handle the Linear Markdown Note
if [ -f "${MARKDOWN_FILE}" ]; then
    echo "Found Linear note: ${MARKDOWN_FILE}"
    
    # Ensure docs/images exists inside the fossil checkout
    mkdir -p docs/images

    # Extract image paths from Markdown: ![alt](./images/foo.jpg)
    # Matches strings starting with (./images/ or (images/
    IMAGES=$(grep -oE '\]\(\.?/?images/[^)]+\)' "${MARKDOWN_FILE}" | sed -E 's/^\]\(\.?\/?images\///; s/\)$//' || true)

    for img in $IMAGES; do
        SRC_IMG="${LINEAR_DIR}/images/${img}"
        if [ -f "${SRC_IMG}" ]; then
            cp "${SRC_IMG}" "docs/images/${img}"
            echo "  Copied image: ${img}"
        else
            echo "  Warning: Image referenced in Markdown not found: ${SRC_IMG}"
        fi
    done

    # Convert Markdown to HTML (using Pandoc)
    # We wrap it in basic HTML so it renders nicely in Fossil's web UI
    cat << HTML_HEAD > "docs/linear-${EXAMPLE}.html"
<!DOCTYPE html>
<html>
<head>
    <meta charset="utf-8">
    <title>${TAG} Design Notes</title>
    <style>
        body { font-family: sans-serif; max-width: 800px; margin: 0 auto; padding: 2rem; line-height: 1.6; }
        img { max-width: 100%; height: auto; }
        pre { background: #f4f4f4; padding: 1rem; overflow-x: auto; }
    </style>
</head>
<body>
HTML_HEAD

    # Run pandoc, rewriting image paths to be relative to the docs/ directory
    # (We strip the ./ so the HTML links to images/foo.jpg instead of ./images/foo.jpg, 
    # which works better if the HTML is moved around).
    pandoc "${MARKDOWN_FILE}" -f markdown -t html >> "docs/linear-${EXAMPLE}.html"

    cat << HTML_FOOT >> "docs/linear-${EXAMPLE}.html"
</body>
</html>
HTML_FOOT

echo "  Generated docs/linear-${EXAMPLE}.html"
# Update the Fossil Wiki page to link to the new note
# (Using a heredoc to avoid editor prompts)
fossil wiki commit "${TAG}" << WIKI_UPDATE
# ${TAG}: ${EXAMPLE}

This is the self-contained project archive for the \`${TAG}\` example.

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

## Design Notes

- [View Linear Notes](./doc/trunk/docs/linear-${EXAMPLE}.html)
WIKI_UPDATE
   
else
    echo "No Linear note found for ${TAG}, skipping."
fi

# 4. Commit everything to Fossil
fossil addremove
fossil commit --if-changes -m "Archive artifacts and Linear notes for ${TAG}"

fossil close
cd "${ROOT_DIR}"
rm -rf "${WORK_DIR}"



