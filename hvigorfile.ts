/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { hvigor } from '@ohos/hvigor';
import { appTasks, OhosAppContext, OhosPluginId } from '@ohos/hvigor-ohos-plugin';
import { existsSync, readFileSync } from 'fs';
import { join } from 'path';

// PreBuild can be skipped on incremental builds. Check once per packaging invocation.
hvigor.nodesEvaluated(() => {
    const packaging = hvigor.getCommandEntryTask()?.some(task => /(?:assemble|package|sign)(?:App|Hap)$/i.test(task));
    if (!packaging) return;

    const app: OhosAppContext = hvigor.getRootNode().getContext(OhosPluginId.OHOS_APP_PLUGIN);
    if (app.getBuildMode() !== 'release') return;

    const name = app.getCurrentProduct().getProductName();
    const profile = app.getBuildProfileOpt().app;
    const product = profile.products?.find(item => item.name === name);
    if (!profile.signingConfigs?.some(item => item.name === product?.signingConfig)) return;

    const config = join(app.getProjectPath(), 'entry/src/main/ets/config/GitHubOAuthConfig.ets');
    const source = existsSync(config) ? readFileSync(config, 'utf8') : '';
    const clientId = source.match(/^\s*export\s+const\s+GITHUB_OAUTH_CLIENT_ID\s*(?::\s*string\s*)?=\s*(['"])([\w.-]+)\1/m);
    if (!clientId) {
        throw new Error(`签名发布包需要 GitHub Star 验证。请在 ${config} 中填写 GITHUB_OAUTH_CLIENT_ID。`);
    }
});

export default {
    system: appTasks,
    plugins:[]
}
