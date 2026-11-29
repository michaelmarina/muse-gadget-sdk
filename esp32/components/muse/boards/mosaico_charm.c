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

/*
 * ESP-Mosaico "charm" profile (CONFIG_MUSE_CHARM). Board layer only: it reads
 * Muse's state (muse_state.h) from a task of its own and never edits the voice
 * or UI pipeline.
 *
 * Haptics (CONFIG_MUSE_CHARM_HAPTICS): the vibration motor on GPIO8, active
 * high, driven like Espressif's bsp_motor_set_strength() (LEDC low speed,
 * timer 0 / channel 0, 10-bit, 5 kHz; nothing else in this firmware uses
 * LEDC). A pattern player on an esp_timer steps through on/off times; a new
 * buzz replaces one running. A low-priority task watches Muse's mode and
 * buzzes on transitions:
 *   -> LISTENING            25 ms            "I'm listening"
 *   THINKING -> SPEAKING    30/60/30         the reply arrived ("got it")
 *   flash rises from 0      40/80/40         reply notification (only with
 *                                            CONFIG_MUSE_REPLY_NOTIFY, and not
 *                                            right after a "got it")
 *   -> ERROR                180 ms
 * Nothing buzzes while the screen sleeps, except a reply arriving.
 *
 * Gestures (CONFIG_MUSE_CHARM_GESTURES): a task owns the BMI270 (0x69 on the
 * board's shared I2C bus; accel 100 Hz, +/-4 g, gyro off) and feeds every
 * sample, in the screen's frame, to imu_events (the SDK's tap/shake/face
 * detector):
 *   double tap          wakes the screen (awake: a poke)
 *   shake               muse_state_make_happy() and a giggle buzz (awake)
 *   face down for 2 s   puts the screen to sleep, while idle
 * Its latest sample also goes to the SDK's lift-to-wake (muse_motion, through
 * the board's motion_read hook), switched in Settings > Auto-sleep.
 * There's no light sleep in this build (CONFIG_PM_ENABLE is off), so polling
 * while the screen sleeps keeps nothing awake that wasn't already.
 */

#include "mosaico_charm.h"

#include <math.h>

#include <stdbool.h>

#include "esp_log.h"
#include "sdkconfig.h"

#if CONFIG_MUSE_CHARM_HAPTICS
#include "driver/ledc.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "muse_state.h"
#if CONFIG_CAPABILITIES_REGISTRY
#include "capabilities_registry.h"
#endif
#endif

#if CONFIG_MUSE_CHARM_GESTURES
#include <stdatomic.h>
#include "bmi270_api.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "imu_events.h"
#include "muse_state.h"
#endif

static const char *TAG = "mosaico.charm";

#if CONFIG_MUSE_CHARM_HAPTICS

#define MOTOR_GPIO 8
#define MOTOR_MODE LEDC_LOW_SPEED_MODE
#define MOTOR_TIMER LEDC_TIMER_0
#define MOTOR_CHANNEL LEDC_CHANNEL_0
#define MOTOR_RES LEDC_TIMER_10_BIT
#define MOTOR_HZ 5000
#define MOTOR_DUTY (((1U << 10) - 1U) * CONFIG_MUSE_CHARM_HAPTIC_STRENGTH / 100U)
#define MAX_STEPS 8
#define WATCH_MS 20          /* the state watcher's poll, awake */
#define WATCH_ASLEEP_MS 100  /* asleep: only a reply can buzz */
#define DEDUPE_US 1500000    /* a flash this soon after a "got it" stays quiet */

static bool s_motor_ok;
static esp_timer_handle_t s_timer;
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;
/* Under s_lock: the pattern being played and the step it's on. */
static uint16_t s_steps[MAX_STEPS];
static int s_n, s_at;

static void motor(bool on)
{
    ledc_set_duty(MOTOR_MODE, MOTOR_CHANNEL, on ? MOTOR_DUTY : 0);
    ledc_update_duty(MOTOR_MODE, MOTOR_CHANNEL);
}

/* esp_timer task: plays the step s_at, then arms itself for the next. */
static void step_cb(void *arg)
{
    (void)arg;
    taskENTER_CRITICAL(&s_lock);
    int at = s_at, n = s_n;
    uint16_t ms = at < n ? s_steps[at] : 0;
    if (at < n) {
        s_at = at + 1;
    }
    taskEXIT_CRITICAL(&s_lock);
    if (at >= n) {
        motor(false);
        return;
    }
    motor((at & 1) == 0);           /* even steps on, odd steps off */
    esp_timer_start_once(s_timer, (uint64_t)ms * 1000);
}

void charm_buzz_pattern(const uint16_t *on_off_ms, int n)
{
    if (!s_motor_ok || !on_off_ms || n <= 0) {
        return;
    }
    if (n > MAX_STEPS) {
        n = MAX_STEPS;
    }
    taskENTER_CRITICAL(&s_lock);
    for (int i = 0; i < n; i++) {
        uint16_t ms = on_off_ms[i];
        s_steps[i] = ms < 1 ? 1 : ms > 1000 ? 1000 : ms;
    }
    s_n = n;
    s_at = 0;
    taskEXIT_CRITICAL(&s_lock);
    /* Start now, whatever the timer was waiting for; if it re-armed itself
     * meanwhile, stop that and start over (as the StopWatch's motor does). */
    for (int i = 0; i < 3 && esp_timer_start_once(s_timer, 0) == ESP_ERR_INVALID_STATE; i++) {
        esp_timer_stop(s_timer);
    }
}

void charm_buzz(uint32_t ms)
{
    uint16_t one = ms < 1 ? 1 : ms > 1000 ? 1000 : (uint16_t)ms;
    charm_buzz_pattern(&one, 1);
}

static const uint16_t PAT_LISTEN[] = { 25 };
static const uint16_t PAT_GOT_IT[] = { 30, 60, 30 };
#if CONFIG_MUSE_REPLY_NOTIFY
static const uint16_t PAT_NOTIFY[] = { 40, 80, 40 };
#endif
static const uint16_t PAT_ERROR[] = { 180 };
#define PLAY(p) charm_buzz_pattern((p), (int)(sizeof(p) / sizeof((p)[0])))

static void watch_task(void *arg)
{
    (void)arg;
    muse_mode_t last = muse_state_mode(NULL);
#if CONFIG_MUSE_REPLY_NOTIFY
    bool flashing = false;
#endif
    int64_t got_it_us = 0;
    for (;;) {
        bool asleep = muse_state_asleep();
        vTaskDelay(pdMS_TO_TICKS(asleep ? WATCH_ASLEEP_MS : WATCH_MS));
        muse_mode_t mode = muse_state_mode(NULL);
        int64_t now = esp_timer_get_time();
        asleep = muse_state_asleep();
        if (mode != last) {
            if (mode == MUSE_MODE_SPEAKING && last == MUSE_MODE_THINKING) {
                PLAY(PAT_GOT_IT);              /* a reply: even asleep */
                got_it_us = now;
            } else if (!asleep && mode == MUSE_MODE_LISTENING) {
                PLAY(PAT_LISTEN);
            } else if (!asleep && mode == MUSE_MODE_ERROR) {
                PLAY(PAT_ERROR);
            }
            last = mode;
        }
#if CONFIG_MUSE_REPLY_NOTIFY
        bool flash = muse_state_flash_level() > 0;
        if (flash && !flashing && (!got_it_us || now - got_it_us > DEDUPE_US)) {
            PLAY(PAT_NOTIFY);
        }
        flashing = flash;
#else
        (void)got_it_us;
#endif
    }
}

#if CONFIG_CAPABILITIES_REGISTRY
static int motor_call(const capability_t *dev, int action, const float *params, int n_params, const char *text)
{
    (void)dev;
    (void)text;
    if (action != 0 || n_params < 1 || !(params[0] >= 1.0f && params[0] <= 1000.0f)) {
        return -1;
    }
    charm_buzz((uint32_t)params[0]);
    return 0;
}

/* The well-known vibration device, exactly as components/muse_apps/sdk/api/api.json has it. */
static const capability_field_t s_buzz_params[] = {
    { "ms", "ms", 1, 1000 },
};
static const capability_action_t s_motor_actions[] = {
    { "buzz", "Buzzes; a new buzz replaces one still running.", s_buzz_params, 1, false },
};
static const capability_t s_motor = {
    .name = "vibration",
    .desc = "Vibration motor inside the charm.",
    .actions = s_motor_actions,
    .n_actions = 1,
    .call = motor_call,
};
#endif

static void haptics_init(void)
{
    const ledc_timer_config_t timer = {
        .speed_mode = MOTOR_MODE,
        .duty_resolution = MOTOR_RES,
        .timer_num = MOTOR_TIMER,
        .freq_hz = MOTOR_HZ,
        .clk_cfg = LEDC_AUTO_CLK,
    };
    const ledc_channel_config_t channel = {
        .gpio_num = MOTOR_GPIO,
        .speed_mode = MOTOR_MODE,
        .channel = MOTOR_CHANNEL,
        .intr_type = LEDC_INTR_DISABLE,
        .timer_sel = MOTOR_TIMER,
        .duty = 0,
        .hpoint = 0,
    };
    const esp_timer_create_args_t args = { .callback = step_cb, .name = "charm_buzz" };
    if (ledc_timer_config(&timer) != ESP_OK || ledc_channel_config(&channel) != ESP_OK
        || esp_timer_create(&args, &s_timer) != ESP_OK) {
        ESP_LOGW(TAG, "vibration motor unavailable: no haptics");
        return;
    }
    s_motor_ok = true;
#if CONFIG_CAPABILITIES_REGISTRY
    capabilities_registry_register(&s_motor);
#endif
    if (xTaskCreate(watch_task, "charm_haptics", 3072, NULL, 2, NULL) != pdPASS) {
        ESP_LOGW(TAG, "no haptics task: the motor answers only apps");
    }
    ESP_LOGI(TAG, "haptics on: GPIO%d, %d %% at %d Hz", MOTOR_GPIO, CONFIG_MUSE_CHARM_HAPTIC_STRENGTH, MOTOR_HZ);
}

#else
void charm_buzz(uint32_t ms) { (void)ms; }
void charm_buzz_pattern(const uint16_t *on_off_ms, int n) { (void)on_off_ms; (void)n; }
#endif /* CONFIG_MUSE_CHARM_HAPTICS */

#if CONFIG_MUSE_CHARM_GESTURES

#define IMU_ADDR 0x69                 /* BSP_IMU_I2C_ADDR: SDO high */
#define ACC_LSB_PER_G 8192.0f         /* +/-4 g, 16 bit */
#define IMU_PERIOD_MS 10              /* 100 Hz, IMU_EVENTS_HZ */
#define FACE_DOWN_SLEEP_MS 2000

/*
 * The screen's frame (x right, y up, z out of the screen) from the chip's
 * axes: screen axis i is chip axis AXIS[i] times SIGN[i]. Measured on a
 * v1.2 board: the identity. Face up flat reads z = +1 g, and upright with
 * USB-C down y = +1 g (gravity points down, so the accelerometer reads +1 g
 * along "up"). The orientation log below checks it on another revision.
 */
static const uint8_t AXIS[3] = { 0, 1, 2 };
static const int8_t SIGN[3] = { 1, 1, 1 };

static bmi270_handle_t s_imu;
static TaskHandle_t s_input;
static atomic_int s_mx, s_my, s_mz;   /* latest sample, milli-g, screen frame */
static atomic_uint s_seq;             /* bumped per sample */
static atomic_bool s_imu_ok;

void mosaico_charm_input_task(TaskHandle_t task)
{
    s_input = task;
}

static void kick_input(void)
{
    TaskHandle_t t = s_input;
    if (t) {
        xTaskNotifyGive(t);   /* out of wait_buttons(), to resume the display */
    }
}

#if CONFIG_MUSE_MOTION_GESTURES
esp_err_t mosaico_charm_motion_enable(bool enable)
{
    /* The gesture task keeps the sensor running either way. */
    return !enable || atomic_load(&s_imu_ok) ? ESP_OK : ESP_ERR_INVALID_STATE;
}

esp_err_t mosaico_charm_motion_read(muse_motion_sample_t *out)
{
    static unsigned last;
    if (!atomic_load(&s_imu_ok)) {
        return ESP_ERR_INVALID_STATE;
    }
    unsigned seq = atomic_load(&s_seq);
    if (seq == last) {
        return ESP_ERR_NOT_FINISHED;
    }
    last = seq;
    out->x = (int16_t)atomic_load(&s_mx);
    out->y = (int16_t)atomic_load(&s_my);
    out->z = (int16_t)atomic_load(&s_mz);
    return ESP_OK;
}
#endif

static bool imu_start(i2c_master_bus_handle_t bus)
{
    if (bmi270_sensor_create_from_master_bus_with_address(bus, IMU_ADDR, &s_imu, NULL,
            BMI2_GYRO_CROSS_SENS_ENABLE | BMI2_CRT_RTOSK_ENABLE) != ESP_OK) {
        if (s_imu) {
            bmi270_sensor_del(&s_imu);
        }
        return false;
    }
    /* The vendor driver otherwise logs every failed sample. */
    esp_log_level_set("BMI2_ESP32", ESP_LOG_NONE);
    struct bmi2_sens_config cfg = { .type = BMI2_ACCEL };
    int8_t r = bmi2_set_adv_power_save(BMI2_DISABLE, s_imu);
    if (r == BMI2_OK) r = bmi2_get_sensor_config(&cfg, 1, s_imu);
    if (r == BMI2_OK) {
        cfg.cfg.acc.odr = BMI2_ACC_ODR_100HZ;
        cfg.cfg.acc.range = BMI2_ACC_RANGE_4G;
        cfg.cfg.acc.bwp = BMI2_ACC_NORMAL_AVG4;
        cfg.cfg.acc.filter_perf = BMI2_PERF_OPT_MODE;
        r = bmi2_set_sensor_config(&cfg, 1, s_imu);
    }
    const uint8_t accel = BMI2_ACCEL, gyro = BMI2_GYRO;
    if (r == BMI2_OK) r = bmi2_sensor_disable(&gyro, 1, s_imu);
    if (r == BMI2_OK) r = bmi2_sensor_enable(&accel, 1, s_imu);
    if (r != BMI2_OK) {
        ESP_LOGW(TAG, "BMI270 configuration failed (%d)", r);
        bmi270_sensor_del(&s_imu);
        return false;
    }
    return true;
}

/* Which chip axis gravity is along, signed (1..3 or -1..-3), or 0 if none
 * clearly: for working out AXIS and SIGN on the bench. */
static int dominant(const int16_t raw[3])
{
    for (int i = 0; i < 3; i++) {
        float g = raw[i] / ACC_LSB_PER_G;
        if (fabsf(g) > 0.8f) {
            return g > 0 ? i + 1 : -(i + 1);
        }
    }
    return 0;
}

#if CONFIG_MUSE_CHARM_HAPTICS
/* Pulses long enough for the motor to spin up (15 ms ones couldn't be felt),
 * played once the shaking has stopped: each shake detection pushes it back,
 * since a buzz is lost in a hand that is still shaking. */
static const uint16_t PAT_GIGGLE[] = { 45, 70, 45, 70, 60 };
#define GIGGLE_AFTER_MS 350
static esp_timer_handle_t s_giggle;
static void giggle_cb(void *arg)
{
    (void)arg;
    charm_buzz_pattern(PAT_GIGGLE, (int)(sizeof(PAT_GIGGLE) / sizeof(PAT_GIGGLE[0])));
}
static void giggle_soon(void)
{
    if (!s_giggle) {
        const esp_timer_create_args_t args = { .callback = giggle_cb, .name = "charm_giggle" };
        if (esp_timer_create(&args, &s_giggle) != ESP_OK) {
            s_giggle = NULL;
            return;
        }
    }
    esp_timer_stop(s_giggle);   /* ESP_ERR_INVALID_STATE when idle: fine */
    esp_timer_start_once(s_giggle, GIGGLE_AFTER_MS * 1000);
}
#endif

static void imu_task(void *arg)
{
    (void)arg;
    imu_events_t ev;
    imu_events_init(&ev);
    int orient = 0, orient_cand = 0, orient_n = 0, errors = 0;
    int64_t face_down_since = 0;
    TickType_t next = xTaskGetTickCount();
    for (;;) {
        vTaskDelayUntil(&next, pdMS_TO_TICKS(IMU_PERIOD_MS));
        struct bmi2_sens_data d = { 0 };
        if (bmi2_get_sensor_data(&d, s_imu) != BMI2_OK) {
            if (++errors == 50) {
                ESP_LOGW(TAG, "BMI270 reads failing");
            }
            continue;
        }
        errors = 0;
        if (!(d.status & BMI2_DRDY_ACC)) {
            continue;
        }
        const int16_t raw[3] = { d.acc.x, d.acc.y, d.acc.z };
        float a[3];
        for (int i = 0; i < 3; i++) {
            a[i] = SIGN[i] * raw[AXIS[i]] / ACC_LSB_PER_G;
        }
        atomic_store(&s_mx, (int)(a[0] * 1000));
        atomic_store(&s_my, (int)(a[1] * 1000));
        atomic_store(&s_mz, (int)(a[2] * 1000));
        atomic_fetch_add(&s_seq, 1);

        /* Bench aid: log each new resting orientation, held for 1 s. */
        int o = dominant(raw);
        if (o != orient_cand) {
            orient_cand = o;
            orient_n = 0;
        } else if (o != orient && ++orient_n >= 100) {
            orient = o;
            static const char AX[] = "xyz";
            if (o) {
                ESP_LOGI(TAG, "imu: gravity along chip %c%c (raw %d %d %d; screen %.2f %.2f %.2f g)",
                         o > 0 ? '+' : '-', AX[(o > 0 ? o : -o) - 1], raw[0], raw[1], raw[2], a[0], a[1], a[2]);
            }
        }

        unsigned e = imu_events_feed(&ev, a);
        bool asleep = muse_state_asleep();
        int64_t now = esp_timer_get_time();
        if (e & IMU_DOUBLE_TAP) {
            ESP_LOGI(TAG, "double tap%s", asleep ? ": waking" : "");
            muse_state_set_asleep(false);   /* wakes, or pokes when awake */
            kick_input();
        }
        if ((e & IMU_SHAKE) && !asleep) {
            ESP_LOGI(TAG, "shake: happy");
            muse_state_make_happy();
#if CONFIG_MUSE_CHARM_HAPTICS
            giggle_soon();
#endif
        }
        /* ev.face: 1 face up, -1 face down (imu_events.h). */
        if (ev.face == -1 && !asleep && muse_state_mode(NULL) == MUSE_MODE_IDLE) {
            if (!face_down_since) {
                face_down_since = now;
            } else if (now - face_down_since >= FACE_DOWN_SLEEP_MS * 1000LL) {
                ESP_LOGI(TAG, "face down: sleeping");
                muse_state_set_asleep(true);
                kick_input();
                face_down_since = 0;
            }
        } else {
            face_down_since = 0;
        }
    }
}

static void gestures_init(i2c_master_bus_handle_t bus)
{
    if (!bus || !imu_start(bus)) {
        ESP_LOGW(TAG, "no BMI270 at 0x%02x: no gestures", IMU_ADDR);
        return;
    }
    atomic_store(&s_imu_ok, true);
    if (xTaskCreate(imu_task, "charm_imu", 4096, NULL, 3, NULL) != pdPASS) {
        atomic_store(&s_imu_ok, false);
        ESP_LOGW(TAG, "no gesture task: no gestures");
        return;
    }
    ESP_LOGI(TAG, "gestures on: BMI270 0x%02x, accel 100 Hz +/-4 g", IMU_ADDR);
}

#endif /* CONFIG_MUSE_CHARM_GESTURES */

void mosaico_charm_init(i2c_master_bus_handle_t bus)
{
    ESP_LOGI(TAG, "charm profile on (bus %s)", bus ? "shared" : "missing");
#if CONFIG_MUSE_CHARM_HAPTICS
    haptics_init();
#endif
#if CONFIG_MUSE_CHARM_GESTURES
    gestures_init(bus);
#endif
}
