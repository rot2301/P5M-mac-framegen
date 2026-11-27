#include "macFrameInterpolator.h"

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#if __has_include(<VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>)
// VTFrameProcessor.h does not pull this header in by itself.
#import <VideoToolbox/VTFrameProcessor.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>
#define P5M_HAS_LOW_LATENCY_INTERPOLATION 1
#else
#define P5M_HAS_LOW_LATENCY_INTERPOLATION 0
#endif

#include <QLoggingCategory>
#include <QString>
#include <QStringList>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <mutex>
#include <vector>

Q_DECLARE_LOGGING_CATEGORY(chiakiGui);

namespace {

QString fourcc(OSType t)
{
	const char c[5] = { char(t >> 24), char(t >> 16), char(t >> 8), char(t), 0 };
	return QStringLiteral("'%1'").arg(QString::fromLatin1(c));
}

QString pixelFormatsOf(NSDictionary *attrs)
{
	id v = attrs[(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey];
	QStringList out;
	if ([v isKindOfClass:[NSNumber class]])
		out << fourcc([(NSNumber *)v unsignedIntValue]);
	else if ([v isKindOfClass:[NSArray class]])
		for (id n in (NSArray *)v)
			if ([n isKindOfClass:[NSNumber class]])
				out << fourcc([(NSNumber *)n unsignedIntValue]);
	return out.isEmpty() ? QStringLiteral("(none)") : out.join(QStringLiteral(", "));
}

double nowSeconds()
{
	return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

// Once-a-second [framegen] numbers. Own mutex: written from the caller of
// submit() and from VideoToolbox's completion threads.
struct Stats
{
	std::mutex mutex;
	std::vector<double> process_ms;   // pairs finished this second
	std::deque<double> intervals;     // recent source frame gaps, for T
	unsigned failed = 0;
	unsigned skipped_busy = 0;
	unsigned over_budget = 0;         // took longer than T/2
	double last_log = 0;

	// Median of the recent gaps between source frames; 0 until known.
	double frameIntervalLocked() const
	{
		if (intervals.size() < 5)
			return 0;
		std::vector<double> v(intervals.begin(), intervals.end());
		std::nth_element(v.begin(), v.begin() + long(v.size() / 2), v.end());
		return v[v.size() / 2];
	}

	void noteInterval(double seconds)
	{
		std::lock_guard<std::mutex> lock(mutex);
		intervals.push_back(seconds);
		while (intervals.size() > 30)
			intervals.pop_front();
	}

	void noteBusy()
	{
		std::lock_guard<std::mutex> lock(mutex);
		skipped_busy++;
	}

	void noteResult(bool ok, double ms)
	{
		std::lock_guard<std::mutex> lock(mutex);
		if (!ok) {
			failed++;
		} else {
			process_ms.push_back(ms);
			const double t = frameIntervalLocked();
			if (t > 0 && ms > t * 1000.0 / 2.0)
				over_budget++;
		}
		const double now = nowSeconds();
		if (last_log == 0)
			last_log = now;
		if (now - last_log < 1.0)
			return;
		const double t_ms = frameIntervalLocked() * 1000.0;
		double mean = 0, p95 = 0, max = 0;
		if (!process_ms.empty()) {
			std::sort(process_ms.begin(), process_ms.end());
			for (double x : process_ms)
				mean += x;
			mean /= double(process_ms.size());
			p95 = process_ms[std::min(process_ms.size() - 1, size_t(double(process_ms.size()) * 0.95))];
			max = process_ms.back();
		}
		qCInfo(chiakiGui).nospace().noquote() << "[framegen] interpolated " << process_ms.size()
			<< " failed " << failed << " skipped (busy) " << skipped_busy
			<< " | process ms mean " << QString::number(mean, 'f', 2)
			<< " p95 " << QString::number(p95, 'f', 2) << " max " << QString::number(max, 'f', 2)
			<< " | source interval " << QString::number(t_ms, 'f', 1) << " ms, budget T/2 "
			<< QString::number(t_ms / 2.0, 'f', 1) << " ms, over budget " << over_budget
			<< " | results discarded (step 2)";
		process_ms.clear();
		failed = skipped_busy = over_budget = 0;
		last_log = now;
	}
};

}

struct MacFrameInterpolator::Impl
{
	// Session setup and (later) processing run here, never on the render,
	// display-link or GUI thread.
	dispatch_queue_t queue = dispatch_queue_create("p5m.framegen", DISPATCH_QUEUE_SERIAL);

	mutable std::mutex mutex;
	int width = 0;          // size asked for by configure()
	int height = 0;
	unsigned generation = 0; // bumped on every configure()/reset()
	bool ready = false;

	id processor = nil; // VTFrameProcessor *
	id configuration = nil; // VTLowLatencyFrameInterpolationConfiguration *
	CVPixelBufferPoolRef destination_pool = nullptr; // from destinationPixelBufferAttributes

	// Previous source frame (+1 retained) and when it came in.
	CVPixelBufferRef previous = nullptr;
	double previous_time = 0;

	// One pair in flight at a time; the next pair is skipped, not queued.
	std::atomic<bool> busy { false };
	Stats stats;

	~Impl()
	{
		dropPreviousLocked();
		if (destination_pool)
			CVPixelBufferPoolRelease(destination_pool);
#if P5M_HAS_LOW_LATENCY_INTERPOLATION
		if (@available(macOS 26.0, *))
			[(VTFrameProcessor *)processor endSession];
#endif
	}

	void dropPreviousLocked()
	{
		if (previous)
			CVPixelBufferRelease(previous);
		previous = nullptr;
		previous_time = 0;
	}

	// Runs on `queue`.
	void start(int w, int h, uint32_t source_format, unsigned gen)
	{
#if P5M_HAS_LOW_LATENCY_INTERPOLATION
		if (@available(macOS 26.0, *)) {
			{
				std::lock_guard<std::mutex> lock(mutex);
				if (gen != generation)
					return;
			}
			endSession();
			const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
			VTLowLatencyFrameInterpolationConfiguration *cfg =
				[[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w
				                                                          frameHeight:h
				                                           numberOfInterpolatedFrames:1];
			if (!cfg) {
				qCWarning(chiakiGui) << "Frame generation: configuration rejected for" << w << "x" << h;
				return;
			}
			QStringList formats;
			bool decoder_format_accepted = false;
			for (NSNumber *n in cfg.frameSupportedPixelFormats) {
				formats << fourcc(n.unsignedIntValue);
				decoder_format_accepted |= n.unsignedIntValue == source_format;
			}
			qCInfo(chiakiGui).noquote() << "Frame generation:" << w << "x" << h
				<< "supported formats" << formats.join(QStringLiteral(", "))
				<< "| source" << pixelFormatsOf(cfg.sourcePixelBufferAttributes)
				<< "| destination" << pixelFormatsOf(cfg.destinationPixelBufferAttributes)
				<< "| decoder output" << fourcc(source_format)
				<< (decoder_format_accepted ? "accepted directly" : "NOT accepted (needs VTPixelTransferSession)");
			if (@available(macOS 27.0, *)) {
				const NSInteger max_dim = [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
				const NSInteger max_px = [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
				qCInfo(chiakiGui) << "Frame generation: limits max dimension" << max_dim << "max pixels" << max_px;
				if ((max_dim > 0 && std::max(w, h) > max_dim) || (max_px > 0 && NSInteger(w) * h > max_px)) {
					qCWarning(chiakiGui) << "Frame generation:" << w << "x" << h << "is over the limits";
					return;
				}
			}
			VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
			NSError *error = nil;
			// startSession can return YES and still report "Model initialization
			// failed" (seen at 1600x900 on macOS 27.2); trust only YES + no error.
			const BOOL ok = [proc startSessionWithConfiguration:cfg error:&error];
			const double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
			if (!ok || error) {
				qCWarning(chiakiGui).noquote() << "Frame generation: session failed for" << w << "x" << h
					<< "after" << ms << "ms:" << QString::fromNSString(error.description ?: @"unknown error");
				[proc endSession];
				return;
			}
			std::lock_guard<std::mutex> lock(mutex);
			if (gen != generation) {
				// configure()/reset() came in while the model was loading.
				[proc endSession];
				return;
			}
			CVPixelBufferPoolRef pool = nullptr;
			const CVReturn pool_status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nullptr,
				(__bridge CFDictionaryRef)cfg.destinationPixelBufferAttributes, &pool);
			if (pool_status != kCVReturnSuccess || !pool) {
				qCWarning(chiakiGui) << "Frame generation: destination pool failed" << pool_status;
				[proc endSession];
				return;
			}
			processor = proc;
			configuration = cfg;
			if (destination_pool)
				CVPixelBufferPoolRelease(destination_pool);
			destination_pool = pool;
			dropPreviousLocked();
			ready = true;
			qCInfo(chiakiGui) << "Frame generation: session ready for" << w << "x" << h << "in" << ms << "ms";
		}
#else
		(void)w; (void)h; (void)source_format; (void)gen;
#endif
	}

	// Runs on `queue`.
	void endSession()
	{
#if P5M_HAS_LOW_LATENCY_INTERPOLATION
		if (@available(macOS 26.0, *)) {
			id proc;
			{
				std::lock_guard<std::mutex> lock(mutex);
				proc = processor;
				processor = nil;
				configuration = nil;
				if (destination_pool)
					CVPixelBufferPoolRelease(destination_pool);
				destination_pool = nullptr;
				dropPreviousLocked();
				ready = false;
			}
			[(VTFrameProcessor *)proc endSession];
		}
#endif
	}
};

MacFrameInterpolator::MacFrameInterpolator()
	: d(std::make_shared<Impl>())
{
}

MacFrameInterpolator::~MacFrameInterpolator() = default;

bool MacFrameInterpolator::supported()
{
#if P5M_HAS_LOW_LATENCY_INTERPOLATION
	if (@available(macOS 26.0, *))
		return VTLowLatencyFrameInterpolationConfiguration.isSupported;
#endif
	return false;
}

void MacFrameInterpolator::configure(int width, int height, uint32_t source_format)
{
	if (width <= 0 || height <= 0)
		return;
	unsigned gen;
	{
		std::lock_guard<std::mutex> lock(d->mutex);
		if (d->width == width && d->height == height)
			return;
		d->width = width;
		d->height = height;
		d->ready = false;
		d->dropPreviousLocked();
		gen = ++d->generation;
	}
	qCInfo(chiakiGui) << "Frame generation: starting session for" << width << "x" << height;
	std::weak_ptr<Impl> weak = d;
	dispatch_async(d->queue, ^{
		if (auto impl = weak.lock())
			impl->start(width, height, source_format, gen);
	});
}

bool MacFrameInterpolator::ready() const
{
	std::lock_guard<std::mutex> lock(d->mutex);
	return d->ready;
}

void MacFrameInterpolator::reset()
{
	{
		std::lock_guard<std::mutex> lock(d->mutex);
		d->width = d->height = 0;
		d->ready = false;
		d->dropPreviousLocked();
		++d->generation;
	}
	std::weak_ptr<Impl> weak = d;
	dispatch_async(d->queue, ^{
		if (auto impl = weak.lock())
			impl->endSession();
	});
}

void MacFrameInterpolator::submit(void *pixel_buffer)
{
#if P5M_HAS_LOW_LATENCY_INTERPOLATION
	if (@available(macOS 26.0, *)) {
		CVPixelBufferRef cur = (CVPixelBufferRef)pixel_buffer;
		if (!cur)
			return;
		const double now = nowSeconds();
		CVPixelBufferRef prev = nullptr;
		double prev_time = 0;
		VTFrameProcessor *proc = nil;
		CVPixelBufferPoolRef pool = nullptr;
		{
			std::lock_guard<std::mutex> lock(d->mutex);
			if (!d->ready || int(CVPixelBufferGetWidth(cur)) != d->width ||
			    int(CVPixelBufferGetHeight(cur)) != d->height) {
				d->dropPreviousLocked();
				return;
			}
			// cur becomes the new previous either way; take over the old one.
			prev = d->previous;
			prev_time = d->previous_time;
			d->previous = CVPixelBufferRetain(cur);
			d->previous_time = now;
			if (!prev)
				return;
			if (d->busy.exchange(true)) {
				CVPixelBufferRelease(prev);
				d->stats.noteInterval(now - prev_time);
				d->stats.noteBusy();
				return;
			}
			proc = (VTFrameProcessor *)d->processor;
			pool = CVPixelBufferPoolRetain(d->destination_pool);
		}
		d->stats.noteInterval(now - prev_time);
		CVPixelBufferRetain(cur);

		std::weak_ptr<Impl> weak = d;
		dispatch_async(d->queue, ^{
			// Releases everything this pair holds and frees the slot.
			auto finish = [weak, prev, cur, pool](CVPixelBufferRef dst, bool ok, double ms) {
				if (dst)
					CVPixelBufferRelease(dst);
				CVPixelBufferRelease(prev);
				CVPixelBufferRelease(cur);
				CVPixelBufferPoolRelease(pool);
				if (auto impl = weak.lock()) {
					impl->stats.noteResult(ok, ms);
					impl->busy.store(false);
				}
			};
			CVPixelBufferRef dst = nullptr;
			if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) != kCVReturnSuccess || !dst) {
				finish(nullptr, false, 0);
				return;
			}
			// Timestamps only need to be ordered; microseconds of arrival time.
			const CMTime t_prev = CMTimeMakeWithSeconds(prev_time, 1000000);
			const CMTime t_cur = CMTimeMakeWithSeconds(now, 1000000);
			const CMTime t_mid = CMTimeMakeWithSeconds((prev_time + now) / 2.0, 1000000);
			VTFrameProcessorFrame *f_prev = [[VTFrameProcessorFrame alloc] initWithBuffer:prev presentationTimeStamp:t_prev];
			VTFrameProcessorFrame *f_cur = [[VTFrameProcessorFrame alloc] initWithBuffer:cur presentationTimeStamp:t_cur];
			VTFrameProcessorFrame *f_dst = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:t_mid];
			VTLowLatencyFrameInterpolationParameters *params = (f_prev && f_cur && f_dst)
				? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:f_cur
				                                                         previousFrame:f_prev
				                                                    interpolationPhase:@[ @0.5f ]
				                                                     destinationFrames:@[ f_dst ]]
				: nil;
			if (!params) {
				finish(dst, false, 0);
				return;
			}
			const double t0 = nowSeconds();
			[proc processWithParameters:params completionHandler:^(id<VTFrameProcessorParameters>, NSError *error) {
				static std::atomic<bool> error_logged { false };
				if (error && !error_logged.exchange(true))
					qCWarning(chiakiGui).noquote() << "Frame generation: process failed:"
						<< QString::fromNSString(error.description);
				// Step 2: the middle frame in dst is thrown away.
				finish(dst, error == nil, (nowSeconds() - t0) * 1000.0);
			}];
		});
		return;
	}
#endif
	(void)pixel_buffer;
}
