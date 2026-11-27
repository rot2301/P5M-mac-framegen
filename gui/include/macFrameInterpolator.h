#ifndef CHIAKI_MAC_FRAME_INTERPOLATOR_H
#define CHIAKI_MAC_FRAME_INTERPOLATOR_H

#include <cstdint>
#include <memory>

// VideoToolbox low-latency frame interpolation (macOS 26+). VideoToolbox
// types stay in the .mm; everything here is safe to include from C++.
class MacFrameInterpolator
{
public:
	MacFrameInterpolator();
	~MacFrameInterpolator();
	MacFrameInterpolator(const MacFrameInterpolator &) = delete;
	MacFrameInterpolator &operator=(const MacFrameInterpolator &) = delete;

	// macOS 26+ and the processor reports itself supported on this Mac.
	static bool supported();

	// Starts a session for this size on a background queue (model loading can
	// take seconds). Same size as the current or pending session: no-op.
	// Never blocks the caller. source_format is the decoder's CVPixelBuffer
	// format (OSType), logged against what the processor accepts.
	void configure(int width, int height, uint32_t source_format);

	// The session for the configured size has started and can process frames.
	bool ready() const;

	// Ends the session and forgets the size.
	void reset();

	// Step 2 (measurement only): pairs this decoded frame (a CVPixelBufferRef,
	// 420v, the configured size) with the previous one and interpolates the
	// middle on the background queue; the result is thrown away and only the
	// timing is logged as [framegen] once a second. Never blocks: a pair that
	// arrives while the previous one is still being processed is skipped.
	void submit(void *pixel_buffer);

	struct Impl;
private:
	std::shared_ptr<Impl> d;
};

#endif // CHIAKI_MAC_FRAME_INTERPOLATOR_H
