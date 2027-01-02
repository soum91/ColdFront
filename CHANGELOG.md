# Changelog

## [build-61] - 2027-01-02

## Verified changes since build-60

- Equinox 1.9.1: the phone stops Turbo itself when the room is far past the set temperature and the Keystone Bridge hasn't ([`8c57581e`](https://github.com/soum91/ColdFront/commit/8c57581efe3728aaae4ffbd015d6368044634624); `ColdFront/App/HomeBridge.swift`, `ColdFront/Model/SmartAuto.swift`, `ColdFront/Model/Store.swift`, and 3 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-60...build-61)

## [build-60] - 2027-01-01

## Verified changes since build-59

- CI: put the rendered chart pictures on the CI log branch ([`aba4064d`](https://github.com/soum91/ColdFront/commit/aba4064d11694b426c08e2f8fd8d1bee3a813f2d); `.github/workflows/build.yml`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-59...build-60)

## [build-59] - 2027-01-01

## Verified changes since build-57

- Simplify two history test fixtures so the compiler can type-check them ([`5146ba54`](https://github.com/soum91/ColdFront/commit/5146ba5427976cc0fa27bf1a367fa34cd9ad0fe0); `tests/AppTests/HistoryTests.swift`)
- Equinox 1.9.0: temperature graph colored by the mode at the time, history kept for good with 1M, 6M, 1Y and All, and backup to iCloud Drive ([`6a83cd09`](https://github.com/soum91/ColdFront/commit/6a83cd092d65c27808514503e3180d7e13725f5b); `.github/workflows/build.yml`, `ColdFront/App/ACWidgetActions.swift`, `ColdFront/Model/History.swift`, and 10 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-57...build-59)

## [build-57] - 2027-01-01

## Verified changes since build-56

- Equinox 1.8.4: changing the Smart temperature or turning the AC on sends mode and temperature straight to the AC, even when the Keystone Bridge doesn't respond ([`a9ba81c6`](https://github.com/soum91/ColdFront/commit/a9ba81c620ad9fe594642fb50eccd8ea4f8c86df); `.github/workflows/build.yml`, `.gitignore`, `ColdFront/API/ConnectLifeClient.swift`, and 9 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-56...build-57)

## [build-56] - 2027-01-01

## Verified changes since build-55

- Equinox 1.8.3: Smart resends heat/cool until the AC reports it, and every command is read back from the AC and repeated once if it was ignored ([`78eee79e`](https://github.com/soum91/ColdFront/commit/78eee79ee7527699f126d221f242d7a528f4b77b); `ColdFront/App/ACWidgetActions.swift`, `ColdFront/App/HomeBridge.swift`, `ColdFront/Model/History.swift`, and 8 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-55...build-56)

## [build-55] - 2026-12-27

## Verified changes since build-54

- Smart: check the bridge is actually running Smart, take over if the AC isn't following it ([`a613b99d`](https://github.com/soum91/ColdFront/commit/a613b99d555c882348b017bb3e140e05af84216e); `ColdFront/App/HomeBridge.swift`, `ColdFront/Model/Store.swift`, `ColdFront/Views/ControlView.swift`, and 1 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-54...build-55)

## [build-54] - 2026-12-25

## Verified changes since build-53

- Smart: stop Equinox fighting the Keystone Bridge (heat flipping to cool at the setpoint) ([`706dbe81`](https://github.com/soum91/ColdFront/commit/706dbe819810d4be08042943df08fd4baf7eb876); `ColdFront/App/HomeBridge.swift`, `ColdFront/Model/SmartAuto.swift`, `ColdFront/Model/Store.swift`, and 2 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-53...build-54)

## [build-53] - 2026-12-06

## Verified changes since build-51

- Fix Smart Turbo directional overshoot and cold-start activation; add regression tests ([`1d2ac063`](https://github.com/soum91/ColdFront/commit/1d2ac0637a11b3c022d6f8d9986914f66f98891c); `.github/workflows/build.yml`, `ColdFront/Model/SmartAuto.swift`, `ColdFront/Model/Store.swift`, and 3 more)
- Only start paired bridge Govee monitoring after Equinox login ([`0ea75056`](https://github.com/soum91/ColdFront/commit/0ea750567fc15a3aa6d1c15decb3fedfa6fe0670); `ColdFront/App/ColdFrontApp.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-51...build-53)

## [build-51] - 2026-11-23

## Verified changes since build-50

- Learn pinned Govee identity from Keystone even while the bridge reading is stale ([`777de906`](https://github.com/soum91/ColdFront/commit/777de906dd9efa5a58b8a8600a6a5ec3bb82065b); `ColdFront/App/HomeBridge.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-50...build-51)

## [build-52] - 2026-11-23

## Verified changes since build-50

- Only start paired bridge Govee monitoring after Equinox login ([`0ea75056`](https://github.com/soum91/ColdFront/commit/0ea750567fc15a3aa6d1c15decb3fedfa6fe0670); `ColdFront/App/ColdFrontApp.swift`)
- Learn pinned Govee identity from Keystone even while the bridge reading is stale ([`777de906`](https://github.com/soum91/ColdFront/commit/777de906dd9efa5a58b8a8600a6a5ec3bb82065b); `ColdFront/App/HomeBridge.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-50...build-52)

## [build-50] - 2026-11-23

## Verified changes since build-49

- Allow Equinox to forward Keystone's exact pinned Govee without a local BLE UUID link ([`45326250`](https://github.com/soum91/ColdFront/commit/45326250c765f47bb3f5a92ca397e2ce1464cf7d); `ColdFront/Model/Govee.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-49...build-50)

## [build-49] - 2026-11-23

## Verified changes since build-48

- Start Equinox Govee scanner when Keystone is paired even without local sensor link ([`67a029ba`](https://github.com/soum91/ColdFront/commit/67a029ba73326a6248a6afc53a2c0afb3a693c1a); `ColdFront/App/ColdFrontApp.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-48...build-49)

## [build-48] - 2026-11-23

## Verified changes since build-47

- Use explicit byte checks for Govee advertised name in Equinox feed ([`fe917d1a`](https://github.com/soum91/ColdFront/commit/fe917d1a14e6abf9a391565578444127c6bef1ff); `ColdFront/Model/Govee.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-47...build-48)

## [build-47] - 2026-11-23

## Verified changes since build-45

- Document Equinox-to-Keystone primary Govee feed ([`5002ed2e`](https://github.com/soum91/ColdFront/commit/5002ed2e611c2bcc308b30544fcff37fabf3ef7e); `README.md`)
- Feed selected Equinox Govee BLE readings to Keystone over local Wi-Fi ([`e8e2ab13`](https://github.com/soum91/ColdFront/commit/e8e2ab13230b81e3c1c48b4c962e0e015dad0835); `ColdFront/Model/Govee.swift`)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-45...build-47)

## [build-44] - 2026-11-07

## Verified changes since build-43

- Turbo auto-off: manual Turbo stops within 3°C of the set temperature ([`e7e7c3ee`](https://github.com/soum91/ColdFront/commit/e7e7c3ee971ffce2339b5ad7e223a46c62bf4a76); `ColdFront/Model/Store.swift`, `ColdFront/Model/TurboGuard.swift`, `ColdFront/Views/ControlView.swift`, and 1 more)

[Inspect exact code changes](https://github.com/soum91/ColdFront/compare/build-43...build-44)

This log records verified, release-specific changes. The [Factual release changelog](.github/workflows/release-changelog.yml) GitHub Action adds entries based on the actual commits between published releases. Entries are not fabricated for older versions that have not been audited.

