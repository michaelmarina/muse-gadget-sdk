/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
#pragma once

#include <stdint.h>

#include "driver/i2c_master.h"
#include "esp_err.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "sdkconfig.h"
#if CONFIG_MUSE_MOTION_GESTURES
#include "muse_motion_core.h"
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* The charm profile (CONFIG_MUSE_CHARM): haptics on the vibration motor and
 * gesture wake from the BMI270, on the board's shared I2C bus. Call once from
 * the board's init(), after the bus is up; failures are logged, not fatal. */
void mosaico_charm_init(i2c_master_bus_handle_t bus);

/* One buzz of ms (clamped to 1..1000). A new buzz or pattern replaces one
 * still running. Safe from any task; never blocks. No-op without haptics. */
void charm_buzz(uint32_t ms);
/* on_off_ms alternates on and off times, starting with on: {30, 60, 30} is
 * two 30 ms taps 60 ms apart. At most 8 steps; each clamped to 1..1000. */
void charm_buzz_pattern(const uint16_t *on_off_ms, int n);

#if CONFIG_MUSE_CHARM_GESTURES
/* The board's wait_buttons() names the input task, so a gesture that wakes
 * or sleeps the screen can end its wait at once. */
void mosaico_charm_input_task(TaskHandle_t task);
#endif
#if CONFIG_MUSE_MOTION_GESTURES
/* muse_board_t's motion hooks for the SDK's lift-to-wake (muse_motion): the
 * charm's IMU task owns the BMI270; these hand over its latest sample (milli-g,
 * screen frame, +z out of the screen). */
esp_err_t mosaico_charm_motion_enable(bool enable);
esp_err_t mosaico_charm_motion_read(muse_motion_sample_t *out);
#endif

#ifdef __cplusplus
}
#endif
