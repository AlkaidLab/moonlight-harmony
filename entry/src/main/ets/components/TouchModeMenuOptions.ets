/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { TouchMode } from '../viewmodel/StreamViewModel';
import { Str } from '../common/Str';

/** Shared labels and descriptions for every touch-mode picker. */
export interface TouchModeMenuOption {
  key: TouchMode;
  title: string;
  subtitle: string;
}

export function getTouchModeMenuOptions(): TouchModeMenuOption[] {
  return [
    {
      key: TouchMode.TRACKPAD,
      title: Str.get($r('app.string.stream_touch_trackpad')),
      subtitle: Str.get($r('app.string.stream_touch_trackpad_desc'))
    },
    {
      key: TouchMode.DIRECT,
      title: Str.get($r('app.string.stream_touch_direct')),
      subtitle: Str.get($r('app.string.stream_touch_direct_desc'))
    },
    {
      key: TouchMode.MOUSE,
      title: Str.get($r('app.string.stream_touch_mouse')),
      subtitle: Str.get($r('app.string.stream_touch_mouse_desc'))
    },
    {
      key: TouchMode.DS5_TOUCHPAD_ZONE,
      title: Str.get($r('app.string.stream_touch_ds5')),
      subtitle: Str.get($r('app.string.stream_touch_ds5_desc'))
    }
  ];
}

export function getTouchModeMenuTitle(mode: TouchMode): string {
  for (const option of getTouchModeMenuOptions()) {
    if (option.key === mode) return option.title;
  }
  return mode;
}
