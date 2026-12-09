#ifndef LUNA_OS_SHIM_H
#define LUNA_OS_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Process spawning and piped I/O (ffmpeg, Wi-Fi CLI, BLE helper) */
uint64_t luna_proc_spawn(uint64_t seq, const uint8_t *cmd, uint64_t cmd_len,
                         const uint8_t *args_nul, uint64_t args_len);
uint64_t luna_proc_write(uint64_t seq, uint64_t h, const uint8_t *buf, uint64_t len);
uint64_t luna_proc_close_stdin(uint64_t seq, uint64_t h);
uint64_t luna_proc_read(uint64_t seq, uint64_t h, uint8_t *buf, uint64_t len, uint64_t timeout_ms);
uint64_t luna_proc_wait(uint64_t seq, uint64_t h, uint64_t kill_first);
uint64_t luna_proc_find_ffmpeg(uint64_t seq, uint8_t *out_buf, uint64_t cap);
uint64_t luna_proc_find_vt_decoder(uint64_t seq, uint8_t *out_buf, uint64_t cap);

/* Interface-pinned TCP & adapter discovery */
uint64_t luna_net_list_adapters(uint64_t seq, uint8_t *out_buf, uint64_t cap);
uint64_t luna_net_connect_pinned(uint64_t seq, const uint8_t *host, uint64_t host_len,
                                 uint64_t port, uint64_t if_index, uint64_t timeout_ms);
uint64_t luna_net_send_pinned(uint64_t seq, uint64_t h, const uint8_t *buf, uint64_t len);
uint64_t luna_net_recv_pinned(uint64_t seq, uint64_t h, uint8_t *buf, uint64_t len, uint64_t timeout_ms);
uint64_t luna_net_close_pinned(uint64_t seq, uint64_t h);

/* POSIX shared-memory LBR1 FrameRing */
uint64_t luna_shm_create(uint64_t seq, const uint8_t *name, uint64_t name_len,
                         uint32_t width, uint32_t height, uint32_t stride, uint32_t slots);
uint64_t luna_shm_write_frame(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len,
                              uint64_t timestamp_ms, uint64_t frame_index);
uint64_t luna_shm_read_seq(uint64_t seq, const uint8_t *name, uint64_t name_len);
uint64_t luna_shm_close(uint64_t seq, uint64_t h, uint64_t unlink_shm);

/* Linux v4l2loopback NV12 writer */
uint64_t luna_v4l2_open(uint64_t seq, const uint8_t *dev, uint64_t dev_len,
                        uint32_t width, uint32_t height);
uint64_t luna_v4l2_write(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len);
uint64_t luna_v4l2_close(uint64_t seq, uint64_t h);

/* Dynamic NDI v5 runtime loader */
uint64_t luna_ndi_init(uint64_t seq);
uint64_t luna_ndi_create_sender(uint64_t seq, const uint8_t *name, uint64_t name_len);
uint64_t luna_ndi_send_nv12(uint64_t seq, uint64_t h, const uint8_t *nv12, uint64_t len,
                            uint32_t width, uint32_t height, uint32_t stride,
                            uint32_t fps_num, uint32_t fps_den);
uint64_t luna_ndi_get_tally(uint64_t seq, uint64_t h);
uint64_t luna_ndi_destroy_sender(uint64_t seq, uint64_t h);

/* OS & file helpers */
uint64_t luna_os_kind(uint64_t seq);
uint64_t luna_sleep_ms(uint64_t seq, uint64_t ms);
uint64_t luna_wall_ms(uint64_t seq);
uint64_t luna_pid(uint64_t seq);
uint64_t luna_file_write_abs(uint64_t seq, const uint8_t *path, uint64_t path_len,
                             const uint8_t *data, uint64_t data_len);
uint64_t luna_file_read_abs(uint64_t seq, const uint8_t *path, uint64_t path_len,
                            uint8_t *out, uint64_t cap);

#ifdef __cplusplus
}
#endif

#endif
