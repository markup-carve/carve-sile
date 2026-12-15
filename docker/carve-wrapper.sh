#!/bin/sh
# Run the CLI from the npm package installed in the image.
exec node /opt/carve/node_modules/@markup-carve/carve/dist/cli.js "$@"
