# Changelog

## 0.1.0 (2026-12-23)


### Features

* add initial UTM driver for Test Kitchen ([ebe0cc5](https://github.com/test-kitchen/kitchen-utm/commit/ebe0cc58cf118402b17cbcf31d0fa2b00d83e1aa))
* attach a disposable disk to UTM guests ([#16](https://github.com/test-kitchen/kitchen-utm/issues/16)) ([a5cbeb1](https://github.com/test-kitchen/kitchen-utm/commit/a5cbeb13ec1bf2bf656b318f69eca98d2acbefb8))
* attach a removable ISO before UTM boot ([#21](https://github.com/test-kitchen/kitchen-utm/issues/21)) ([1dd3cac](https://github.com/test-kitchen/kitchen-utm/commit/1dd3caceffede904dc5573d613a0bd6e340c1ad3))
* configure UTM CPU and memory ([#5](https://github.com/test-kitchen/kitchen-utm/issues/5)) ([3de3b82](https://github.com/test-kitchen/kitchen-utm/commit/3de3b82f47975902802c570cca6cf6078889f239))
* forward SSH to UTM guests ([#4](https://github.com/test-kitchen/kitchen-utm/issues/4)) ([8feeb5c](https://github.com/test-kitchen/kitchen-utm/commit/8feeb5c0b5d0b8316d0829385f7905bec7b94ea6))
* grow managed UTM test disks ([#20](https://github.com/test-kitchen/kitchen-utm/issues/20)) ([7f2b368](https://github.com/test-kitchen/kitchen-utm/commit/7f2b368ab956bdfe0e5cb8a39b09ff63d505655c))
* halt UTM guests gracefully ([#12](https://github.com/test-kitchen/kitchen-utm/issues/12)) ([4426312](https://github.com/test-kitchen/kitchen-utm/commit/4426312d5a776f150b8c3e0601b7b8c5b66b37b0))
* mount QEMU VirtFS synced folders ([#18](https://github.com/test-kitchen/kitchen-utm/issues/18)) ([3ecb5a4](https://github.com/test-kitchen/kitchen-utm/commit/3ecb5a4060b02dd2df1537211a5dc513a7b876bf))
* package managed UTM boxes ([#26](https://github.com/test-kitchen/kitchen-utm/issues/26)) ([8961752](https://github.com/test-kitchen/kitchen-utm/commit/8961752330da5cc2398bd73962b7f412cccf8a81))
* reboot managed UTM Linux guests ([#14](https://github.com/test-kitchen/kitchen-utm/issues/14)) ([a73d0dd](https://github.com/test-kitchen/kitchen-utm/commit/a73d0ddccb060faa3e7e2ca78503170d3b0a5913))
* reload UTM guests with updated sizing ([#13](https://github.com/test-kitchen/kitchen-utm/issues/13)) ([1164d06](https://github.com/test-kitchen/kitchen-utm/commit/1164d06d31fe37f040f5632c738a6965c26aee7f))
* report live UTM instance status ([#6](https://github.com/test-kitchen/kitchen-utm/issues/6)) ([fa301d1](https://github.com/test-kitchen/kitchen-utm/commit/fa301d1f7989732e5d36f71784a85e2e48180528))
* support explicit UTM network bridging ([#22](https://github.com/test-kitchen/kitchen-utm/issues/22)) ([8289b49](https://github.com/test-kitchen/kitchen-utm/commit/8289b4969070be5461220af160ef78b7b14f9e15))
* support headless QEMU guests ([#15](https://github.com/test-kitchen/kitchen-utm/issues/15)) ([4f46fa2](https://github.com/test-kitchen/kitchen-utm/commit/4f46fa2eb3482606687d29e2f6d0bdf2c62c7c2e))
* support UTM host-only networking ([#19](https://github.com/test-kitchen/kitchen-utm/issues/19)) ([f3e74ed](https://github.com/test-kitchen/kitchen-utm/commit/f3e74edba33cace3b0c49ef06e6ae7cab59c295d))
* support UTM VM snapshots ([#3](https://github.com/test-kitchen/kitchen-utm/issues/3)) ([5fa662f](https://github.com/test-kitchen/kitchen-utm/commit/5fa662fe0feffbb14e1517b32cad36d6d7c3aebf))
* suspend and resume UTM guests ([#9](https://github.com/test-kitchen/kitchen-utm/issues/9)) ([a7b55b2](https://github.com/test-kitchen/kitchen-utm/commit/a7b55b244d3fabf93aceb5922871e417a2379c67))


### Bug Fixes

* allow Test Kitchen 5 ([#36](https://github.com/test-kitchen/kitchen-utm/issues/36)) ([1fd16cd](https://github.com/test-kitchen/kitchen-utm/commit/1fd16cd3823351dabd228cfee7b7c198e94aa310))
* lock concurrent UTM instance lifecycle transitions ([#23](https://github.com/test-kitchen/kitchen-utm/issues/23)) ([71d4e53](https://github.com/test-kitchen/kitchen-utm/commit/71d4e531489875defa176c1e44718f2735573920))
* require Test Kitchen 4.3.0 for remote UTM boxes ([#42](https://github.com/test-kitchen/kitchen-utm/issues/42)) ([1a54f9f](https://github.com/test-kitchen/kitchen-utm/commit/1a54f9f7ea4db0ec5d8a4a528635172ab27f062c))
* serialize UTM VM start requests ([#7](https://github.com/test-kitchen/kitchen-utm/issues/7)) ([d3bd3b2](https://github.com/test-kitchen/kitchen-utm/commit/d3bd3b21c8a205112346c7fb7e9763d6c9f8088a))
* wait for a reachable UTM guest address ([#10](https://github.com/test-kitchen/kitchen-utm/issues/10)) ([55425ea](https://github.com/test-kitchen/kitchen-utm/commit/55425eaa0e791d21fd7531f07fe0bf5162b391a9))
