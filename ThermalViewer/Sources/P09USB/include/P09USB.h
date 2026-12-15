#pragma once
#include <stdint.h>
#include <stddef.h>

/// Reads a factory file (e.g. 0x0B = gain matrix) from the P09 at the given USB locationID through
/// the camera's UVC extension unit. Returns the number of bytes stored in `out`, or a negative error.
long p09_read_file(uint32_t locationID, uint8_t fileType, uint8_t *out, size_t capacity);

/// Sets the thermal stream type (command 2039): 0x16 = Stream22 (camera sends its NUC background file
/// in-band at the next stream start), 0x15 = Stream21 (image frames only). Returns 0 on success.
long p09_set_stream_type(uint32_t locationID, uint8_t streamType);

/// Reads the thermometry calibration file (command 2054, "TMMODULE", ~14 KB). Returns its size or a negative error.
long p09_read_thermometry(uint32_t locationID, uint8_t *out, size_t capacity);
/// Writes one sensor register (command 2148, as the vendor app does at start-up). Returns 0 on success.
long p09_set_register(uint32_t locationID, int reg, int value);
/// Reads NUC_PARAM (command 2150) of the given type into 10 floats. Type 1 slot 0 = responsivity factor k
/// (integration time = 39 + 50 k). Returns 10 on success, negative on error.
long p09_read_nuc_param(uint32_t locationID, uint32_t type, float *out10);
