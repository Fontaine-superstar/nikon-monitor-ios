# Nikon Monitor 修改规范

These rules apply to every change to this project, starting with the conversation on 2026-12-18.

1. All work is based on the pre-rename `Z30Monitor` project.
2. After every edit, deliver a rebuilt `.ipa` with `./package_ipa.sh`; the version/build number comes from the bundle.
3. For a bug fix or a new camera-control feature, first look in OpenZCine (and the shared OpenCine modules it is built on) for a reusable implementation. Prefer reusing or porting that implementation, including its protocol ordering and state handling.
4. For a new feature that is not camera control, first search GitHub for related projects. Report the candidate, its licence, the scope of the change and alternatives to the user, and wait for explicit confirmation before adopting it.
5. UI changes follow Apple's iOS Human Interface Guidelines: system controls and materials (native Liquid Glass), clear hierarchy, safe-area avoidance, legible contrast, adequate hit targets. Do not imitate system materials by hand or shrink controls without permission.
6. Record every change in `CHANGE_LOG.md`. For each feature, mark the matching task in `TASK_PLAN.md` when it is complete.

The user's instructions in the conversation take precedence over this file.
