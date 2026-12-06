# carve-sile

[![CI](https://img.shields.io/github/actions/workflow/status/markup-carve/carve-sile/test.yml?branch=main&label=CI)](https://github.com/markup-carve/carve-sile/actions/workflows/test.yml)
[![License](https://img.shields.io/github/license/markup-carve/carve-sile)](LICENSE)

Experimental Carve 0.2 input support for SILE and resilient.sile. It reads the Carve 0.2 tree from `carve ast` and typesets with a Lua renderer. See the [Carve documentation](https://markup-carve.github.io/carve/).

## Install

```sh
luarocks make carve-sile-dev-1.rockspec
```

## Usage

```sh
sile -u inputters.carve examples/smoke.crv
```

## Documentation

- [Carve documentation](https://markup-carve.github.io/carve/)
- [Guide](docs/guide.md)
- [Documentation index](docs/README.md)
