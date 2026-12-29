# Changelog

## Unreleased

### Features

* HTTP/3 support over QUIC via `:quic_h3`. New `protocol: :http3` pool option with `quic_opts` and `h3_settings` knobs. Includes coordinator + per-connection workers, buffered and streaming requests/responses, request body streaming, GOAWAY-driven drain, and connection-level telemetry under `[:quiver, :connection, :http3, ...]`. See `guides/http3.md` for usage, configuration, and known limitations.

## [0.5.0](https://github.com/edlontech/quiver/compare/v0.4.3...v0.5.0) (2026-12-29)


### Features

* **http3:** Fix 0-RTT opt-in, protect credentials, race addresses and report QUIC stats ([7a55e9e](https://github.com/edlontech/quiver/commit/7a55e9ef4157a68c399de9a02220d99df6a51b84))

## [0.4.3](https://github.com/edlontech/quiver/compare/v0.4.2...v0.4.3) (2026-11-16)


### Bug Fixes

* Fixed draining ([5442d54](https://github.com/edlontech/quiver/commit/5442d54192678f12c7d73681afc3fc24fe7797c6))
* Honor receive_timeout as per-chunk idle timeout for streamed responses ([8a6108b](https://github.com/edlontech/quiver/commit/8a6108bb8bccaaf1e03bcfec0a048e78ad014925))

## [0.4.2](https://github.com/edlontech/quiver/compare/v0.4.1...v0.4.2) (2026-09-25)


### Bug Fixes

* **deps:** Updated quic to 2.0 ([94b244f](https://github.com/edlontech/quiver/commit/94b244f3f06bcbf560ef5706ee7e4cb4924aaea2))

## [0.4.1](https://github.com/edlontech/quiver/compare/v0.4.0...v0.4.1) (2026-08-04)


### Bug Fixes

* **deps:** Updated dependencies and elixir to 1.20 ([4cffa94](https://github.com/edlontech/quiver/commit/4cffa94ae56e8e066b4ff9477b806383b442452a))

## [0.4.0](https://github.com/edlontech/quiver/compare/v0.3.0...v0.4.0) (2026-06-05)


### Features

* **http3:** add 0-RTT early data support (RFC 8470) ([ad4aa1c](https://github.com/edlontech/quiver/commit/ad4aa1cdc8763f1c046397a075a4d5896c8ed2ef))


### Bug Fixes

* Fixes QUIC concurrency ([6eadca6](https://github.com/edlontech/quiver/commit/6eadca6d3f4ebb8cf1df387929e4051ecbf9bd90))
* **http/2/3:** Improved pool management ([170944c](https://github.com/edlontech/quiver/commit/170944cec6aaf33c40e4f74ac8d21b6fc1252e82))
* **http3:** repair failing and slow datagram and early-data integration tests ([ca7e59f](https://github.com/edlontech/quiver/commit/ca7e59f16ca71bbcd0ea9f008960f285824383b7))
* Update QUIC ([8c466fd](https://github.com/edlontech/quiver/commit/8c466fd7db53e734ff2e307c188a60badda662fa))

## [0.3.0](https://github.com/edlontech/quiver/compare/v0.2.1...v0.3.0) (2026-05-21)


### Features

* Derive the Inspect protocol for structs ([fa0b35d](https://github.com/edlontech/quiver/commit/fa0b35d4a0bdb78e71bea6e15621da6016b243ab))
* **http3:** add RFC 9297 datagram channel support ([1cb8eac](https://github.com/edlontech/quiver/commit/1cb8eac5873a4ed7c74afdb29bcc74306a2e6c8e))
* initial support for HTTP/3 ([7067fe5](https://github.com/edlontech/quiver/commit/7067fe522e1f9366dd9f626c0a3cc7d164655ec2))


### Bug Fixes

* **http3:** Fixed GOAWAY race-condition ([e669f2f](https://github.com/edlontech/quiver/commit/e669f2fd2d5e6e7123d5f0115659ed2cb86bed3a))

## [0.2.1](https://github.com/edlontech/quiver/compare/v0.2.0...v0.2.1) (2026-04-20)


### Bug Fixes

* Update Deps and getting rid of Typedstruct ([5798f23](https://github.com/edlontech/quiver/commit/5798f235ad15dde98d0f0d2e0fb020f36681cd7c))

## [0.2.0](https://github.com/edlontech/quiver/compare/v0.1.3...v0.2.0) (2026-03-07)


### Features

* 101 upgrade mechanism with transport handoff ([ed75115](https://github.com/edlontech/quiver/commit/ed751159e5bc206c750e77e0629b3abd33bda3fe))
* proxy support with CONNECT tunneling ([8d3047d](https://github.com/edlontech/quiver/commit/8d3047d417a23e6538aae662833335fea932b35a))
* request body streaming for HTTP/1.1 and HTTP/2 ([c7504fd](https://github.com/edlontech/quiver/commit/c7504fd535636b1e1efd7351d7624be3eafd2582))


### Bug Fixes

* RFC Compliance Improvement ([acceb1d](https://github.com/edlontech/quiver/commit/acceb1def5c2bf6faf90b859efc22faef7c945ef))

## [0.1.3](https://github.com/edlontech/quiver/compare/v0.1.2...v0.1.3) (2026-03-06)


### Bug Fixes

* Using markdown benchee ([a05bcea](https://github.com/edlontech/quiver/commit/a05bceae3d2d300b145899edc829918298e1bad7))

## [0.1.2](https://github.com/edlontech/quiver/compare/v0.1.1...v0.1.2) (2026-03-06)


### Bug Fixes

* Fixed connection leak in HTTP/2 ([a4b8798](https://github.com/edlontech/quiver/commit/a4b8798d0e5a25864c6ae6ffe18ed6e33abaffbe))
* Fixed lower-case header for http/2, according to the RFC ([9d38e2c](https://github.com/edlontech/quiver/commit/9d38e2c7c28f7a2209856e1ea21dcae26938e1aa))
* Improved HTTP/2 performance ([5fc4622](https://github.com/edlontech/quiver/commit/5fc46226d732aaba7c410358eeeddeae40e6c370))
* Running benchmark on CI ([a59acda](https://github.com/edlontech/quiver/commit/a59acda50aa89661322f79a7cd804822751a7709))

## [0.1.1](https://github.com/edlontech/quiver/compare/v0.1.0...v0.1.1) (2026-03-05)


### Bug Fixes

* Fix TLS wildcard SAN matching for OTP 27+ ([ef70ed2](https://github.com/edlontech/quiver/commit/ef70ed20130d3b22aad44b07c59f91724d3dbe99))

## 0.1.0 (2026-03-04)


### Features

* Added Tesla adapter ([443ce43](https://github.com/edlontech/quiver/commit/443ce43edf5826542e012927f6da553daccc955f))
* Config validation and supervision tree ([6d0e0d6](https://github.com/edlontech/quiver/commit/6d0e0d689ada955861b2055cf33a5656acf15eb3))
* Default supervisor name so clients don't need to pass it ([cc882f5](https://github.com/edlontech/quiver/commit/cc882f5c6ff048efbcb2760f2cc12421a795bd16))
* HTTP/1 connection pool with NimblePool ([a587bff](https://github.com/edlontech/quiver/commit/a587bff25dc5029ef2d3df69e02561f4ec668d71))
* HTTP/1 connection with keep-alive ([b939476](https://github.com/edlontech/quiver/commit/b939476fe65aad458d234f7ea9c94eae65c94e40))
* HTTP/2 connection with HPACK and ALPN ([f60b9ae](https://github.com/edlontech/quiver/commit/f60b9ae8c8236fb75a96f510c02fa110ba98ed85))
* HTTP/2 pool with coordinator and connection worker ([8106d92](https://github.com/edlontech/quiver/commit/8106d92b9677fb59a6ea2fa3a00e4318d8965e8b))
* Pool manager with dynamic routing ([243c1a9](https://github.com/edlontech/quiver/commit/243c1a9f034766aaa79a4bf720e9d27b54276704))
* Project setup with error system and data structures ([2da80ac](https://github.com/edlontech/quiver/commit/2da80acbc084e1e0e1243134cdeb5065aa29b3f7))
* Public request API ([bfaec03](https://github.com/edlontech/quiver/commit/bfaec03e72b814c9b5a5fae3934d25023999c24c))
* Streaming response support ([d18db59](https://github.com/edlontech/quiver/commit/d18db5914b657eff0af4427b3116620cfc4cfd42))
* Telemetry instrumentation ([9c0df30](https://github.com/edlontech/quiver/commit/9c0df30ee8a22ad45805ad4b19d9db32feb0e1d4))
* Transport layer with TCP and SSL ([c0dbccc](https://github.com/edlontech/quiver/commit/c0dbccc5fa608d26b8396b5eb6d8865ed373bcf7))


### Bug Fixes

* Fixed ALPN pool detectin ([dbc96de](https://github.com/edlontech/quiver/commit/dbc96de41717fd1985834299215c474807cd6bad))

## Changelog
