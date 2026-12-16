// libFuzzer harness for the vvdec public C API, driven the way an application drives it.
//
// The input is a VVC Annex-B elementary stream. It is split at 00 00 01 start codes (one NAL unit per
// access unit, as vvdecapp's readBitstreamFromFile does) and each piece is passed to vvdec_decode().
// The decoder runs with no worker threads (threads = 0 -> ThreadPool with 0 threads, see
// DecLib::create), so every input is decoded deterministically on the calling thread, picture-hash
// verification and film grain synthesis on. Each output frame is read like an application would: the
// plane samples, the picture attributes (VUI/HRD/OLS-HRD/SPS info) and every SEI type through
// vvdec_find_frame_sei(). Remaining pictures are drained with vvdec_flush(), aborting on a stuck flush
// as upstream's harness does.
//
// Built twice (mayhem/build.sh):
//   vvdec_nal_fuzzer      default configuration (VVDEC_ERR_HANDLING_OFF, library-owned picture buffers)
//   vvdec_errcont_fuzzer  -DVVDEC_FUZZ_ERRCONT: errHandlingFlags = VVDEC_ERR_HANDLING_TRY_CONTINUE and
//                         the picture buffers come from the application through
//                         vvdec_decoder_open_with_allocator(), like `vvdecapp --extern`.
//
// State: a fresh decoder is opened and closed for every input; nothing survives between inputs.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include <vvdec/vvdec.h>

namespace
{
volatile uint64_t g_sink;   // keeps the reads below from being optimized away

#ifdef VVDEC_FUZZ_ERRCONT
// Application-side picture buffers, reference counted like vvdecapp's BufferStorage.
struct ExtBuffer
{
  void* mem;
  int   refs;
};

void* bufCreate( void*, vvdecComponentType, uint32_t size, uint32_t alignment, void** allocator )
{
  if( alignment < sizeof( void* ) || ( alignment & ( alignment - 1 ) ) )
  {
    alignment = 64;
  }
  void* mem = nullptr;
  if( posix_memalign( &mem, alignment, size ? size : 1 ) != 0 )
  {
    return nullptr;
  }
  ExtBuffer* b = new ExtBuffer{ mem, 1 };
  *allocator   = b;
  return mem;
}

void bufUnref( void*, void* allocator )
{
  ExtBuffer* b = static_cast<ExtBuffer*>( allocator );
  if( b && --b->refs == 0 )
  {
    free( b->mem );
    delete b;
  }
}
#endif

// Every named payload type in include/vvdec/sei.h (the values are not contiguous).
const vvdecSEIPayloadType kSeiTypes[] = {
  VVDEC_BUFFERING_PERIOD,
  VVDEC_PICTURE_TIMING,
  VVDEC_FILLER_PAYLOAD,
  VVDEC_USER_DATA_REGISTERED_ITU_T_T35,
  VVDEC_USER_DATA_UNREGISTERED,
  VVDEC_FILM_GRAIN_CHARACTERISTICS,
  VVDEC_FRAME_PACKING,
  VVDEC_PARAMETER_SETS_INCLUSION_INDICATION,
  VVDEC_DECODING_UNIT_INFO,
  VVDEC_DECODED_PICTURE_HASH,
  VVDEC_SCALABLE_NESTING,
  VVDEC_MASTERING_DISPLAY_COLOUR_VOLUME,
  VVDEC_DEPENDENT_RAP_INDICATION,
  VVDEC_EQUIRECTANGULAR_PROJECTION,
  VVDEC_SPHERE_ROTATION,
  VVDEC_REGION_WISE_PACKING,
  VVDEC_OMNI_VIEWPORT,
  VVDEC_GENERALIZED_CUBEMAP_PROJECTION,
  VVDEC_FRAME_FIELD_INFO,
  VVDEC_SUBPICTURE_LEVEL_INFO,
  VVDEC_SAMPLE_ASPECT_RATIO_INFO,
  VVDEC_CONTENT_LIGHT_LEVEL_INFO,
  VVDEC_ALTERNATIVE_TRANSFER_CHARACTERISTICS,
  VVDEC_AMBIENT_VIEWING_ENVIRONMENT,
  VVDEC_CONTENT_COLOUR_VOLUME,
};

void consumeFrame( vvdecDecoder* dec, vvdecFrame* frame )
{
  uint64_t acc = frame->width ^ ( uint64_t( frame->height ) << 16 ) ^ frame->bitDepth ^ frame->sequenceNumber;
  for( uint32_t c = 0; c < frame->numPlanes && c < VVDEC_MAX_NUM_COMPONENT; c++ )
  {
    const vvdecPlane& p = frame->planes[c];
    if( !p.ptr )
    {
      continue;
    }
    const uint32_t rowBytes = p.width * p.bytesPerSample;
    for( uint32_t y = 0; y < p.height; y++ )
    {
      const unsigned char* row = p.ptr + size_t( y ) * p.stride;
      // first, middle and last sample of every row: touches the whole plane extent cheaply
      acc += row[0];
      if( rowBytes )
      {
        acc += row[rowBytes / 2] + row[rowBytes - 1];
      }
    }
  }

  if( const vvdecPicAttributes* a = frame->picAttributes )
  {
    acc += a->nalType + a->sliceType + a->temporalLayer + uint64_t( a->poc ) + a->bits + a->picHashError;
    if( a->vui )
    {
      acc += a->vui->aspectRatioIdc + a->vui->sarWidth + a->vui->sarHeight + a->vui->colourPrimaries + a->vui->matrixCoefficients;
    }
    if( a->hrd )
    {
      acc += a->hrd->numUnitsInTick + a->hrd->timeScale + a->hrd->hrdCpbCnt;
    }
    if( a->olsHrd )
    {
      for( int i = 0; i < 32; i++ )
      {
        acc += a->olsHrd->bitRateValueMinus1[i][0] + a->olsHrd->cpbSizeValueMinus1[i][1];
      }
    }
    if( a->seqInfo )
    {
      acc += a->seqInfo->maxWidth + a->seqInfo->maxHeight + a->seqInfo->maxNumReorderPics;
    }
  }

  for( vvdecSEIPayloadType t : kSeiTypes )
  {
    vvdecSEI* sei = vvdec_find_frame_sei( dec, t, frame );
    if( sei && sei->payload )
    {
      const unsigned char* b = static_cast<const unsigned char*>( sei->payload );
      for( unsigned int i = 0; i < sei->size; i++ )
      {
        acc += b[i];
      }
    }
  }
  g_sink = g_sink + acc;
}

// Decoding continues on VVDEC_OK, VVDEC_TRY_AGAIN and VVDEC_ERR_DEC_INPUT (the codes vvdecapp keeps
// going on); any other code ends this input.
bool keepGoing( int ret )
{
  return ret == VVDEC_OK || ret == VVDEC_TRY_AGAIN || ret == VVDEC_ERR_DEC_INPUT;
}

// Returns the offset of the next 00 00 01 start code at or after pos, or size if there is none.
size_t nextStartCode( const uint8_t* data, size_t size, size_t pos )
{
  for( size_t i = pos; i + 3 <= size; i++ )
  {
    if( data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 )
    {
      return i;
    }
  }
  return size;
}
}   // namespace

extern "C" int LLVMFuzzerTestOneInput( const uint8_t* data, size_t size )
{
  vvdecParams params;
  vvdec_params_default( &params );
  params.threads            = 0;   // no worker threads: deterministic, single-threaded scheduler path
  params.parseDelay         = 0;
  params.logLevel           = VVDEC_SILENT;
  params.verifyPictureHash  = true;
  params.filmGrainSynthesis = true;
#ifdef VVDEC_FUZZ_ERRCONT
  params.errHandlingFlags   = VVDEC_ERR_HANDLING_TRY_CONTINUE;
  vvdecDecoder* dec         = vvdec_decoder_open_with_allocator( &params, bufCreate, bufUnref );
#else
  params.errHandlingFlags   = VVDEC_ERR_HANDLING_OFF;
  vvdecDecoder* dec         = vvdec_decoder_open( &params );
#endif
  if( !dec )
  {
    return -1;
  }

  vvdecAccessUnit au;
  vvdec_accessUnit_default( &au );

  // Split at start codes. Each NAL unit keeps its own leading start code (the decoder expects Annex-B).
  int    ret   = VVDEC_OK;
  size_t start = nextStartCode( data, size, 0 );
  if( start != 0 && start < size )
  {
    start = 0;   // leading garbage before the first start code goes in with the first NAL unit
  }
  uint64_t cts = 0;
  while( start < size && keepGoing( ret ) )
  {
    size_t end = nextStartCode( data, size, start + 3 );
    // a zero byte right before the next 00 00 01 belongs to a 4-byte start code of the next unit
    if( end < size && end > start + 3 && data[end - 1] == 0 )
    {
      end--;
    }
    std::vector<uint8_t> nal( data + start, data + end );
    au.payload         = nal.data();
    au.payloadSize     = static_cast<int>( nal.size() );
    au.payloadUsedSize = static_cast<int>( nal.size() );
    au.cts             = cts++;
    au.ctsValid        = true;

    vvdecFrame* frame = nullptr;
    ret               = vvdec_decode( dec, &au, &frame );
    if( frame )
    {
      consumeFrame( dec, frame );
      vvdec_frame_unref( dec, frame );
    }
    start = end;
  }

  // Drain: vvdec_flush() returns VVDEC_EOF once every picture has been output. Like upstream's
  // tests/fuzzing/vvdec_fuzzer.cpp, more than 32 successive flush calls that return an error code
  // and no frame mean the decoder is stuck: abort, so it is reported as a defect, not a timeout.
  if( keepGoing( ret ) )
  {
    int numFailed = 0;
    for( ;; )
    {
      vvdecFrame* frame = nullptr;
      ret               = vvdec_flush( dec, &frame );
      if( frame )
      {
        consumeFrame( dec, frame );
        vvdec_frame_unref( dec, frame );
      }
      if( !keepGoing( ret ) )
      {
        break;
      }
      if( ret == VVDEC_OK || frame )
      {
        numFailed = 0;
      }
      else if( ++numFailed > 32 )
      {
        fprintf( stderr, "ERROR: probably infinite loop of vvdec_flush() calls: %d successive calls returned %d\n", numFailed, ret );
        abort();
      }
    }
  }

  vvdec_decoder_close( dec );
  return 0;
}
