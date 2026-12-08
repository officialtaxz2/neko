#include "gst.h"

static void gstreamer_pipeline_log(GstPipelineCtx *ctx, char* level, const char* format, ...) {
  va_list argptr;
  va_start(argptr, format);
  char buffer[1024];
  vsnprintf(buffer, sizeof(buffer), format, argptr);
  va_end(argptr);
  goPipelineLog(ctx->pipelineId, level, buffer);
}

static gboolean gstreamer_bus_call(GstBus *bus, GstMessage *msg, gpointer user_data) {
  GstPipelineCtx *ctx = (GstPipelineCtx *)user_data;

  switch (GST_MESSAGE_TYPE(msg)) {
    case GST_MESSAGE_EOS: {
      gstreamer_pipeline_log(ctx, "fatal", "end of stream");
      break;
    }

    case GST_MESSAGE_STATE_CHANGED: {
      GstState old_state, new_state;
      gst_message_parse_state_changed(msg, &old_state, &new_state, NULL);

      gstreamer_pipeline_log(ctx, "debug",
        "element %s changed state from %s to %s",
          GST_OBJECT_NAME(msg->src),
          gst_element_state_get_name(old_state),
          gst_element_state_get_name(new_state));
      break;
    }

    case GST_MESSAGE_TAG: {
      GstTagList *tags = NULL;
      gst_message_parse_tag(msg, &tags);

      gstreamer_pipeline_log(ctx, "debug",
        "got tags from element %s",
          GST_OBJECT_NAME(msg->src));

      gst_tag_list_unref(tags);
      break;
    }

    case GST_MESSAGE_ERROR: {
      GError *err = NULL;
      gchar *dbg_info = NULL;
      gst_message_parse_error(msg, &err, &dbg_info);

      gstreamer_pipeline_log(ctx, "error",
        "error from element %s: %s",
          GST_OBJECT_NAME(msg->src), err->message);
      gstreamer_pipeline_log(ctx, "warn",
        "debugging info: %s",
          (dbg_info) ? dbg_info : "none");

      g_error_free(err);
      g_free(dbg_info);
      break;
    }

    default:
      gstreamer_pipeline_log(ctx, "trace", "unknown message");
      break;
  }

  return TRUE;
}

GstPipelineCtx *gstreamer_pipeline_create(char *pipelineStr, int pipelineId, gboolean runningTimeSamples, GError **error) {
  GstElement *pipeline = gst_parse_launch(pipelineStr, error);
  if (pipeline == NULL) return NULL;

  // create gstreamer pipeline context
  GstPipelineCtx *ctx = calloc(1, sizeof(GstPipelineCtx));
  ctx->pipelineId = pipelineId;
  ctx->pipeline = pipeline;
  ctx->runningTimeSamples = runningTimeSamples;

  GstBus *bus = gst_pipeline_get_bus(GST_PIPELINE(pipeline));
  gst_bus_add_watch(bus, gstreamer_bus_call, ctx);
  gst_object_unref(bus);

  return ctx;
}

static GstFlowReturn gstreamer_send_new_sample_handler(GstElement *object, gpointer user_data) {
  GstPipelineCtx *ctx = (GstPipelineCtx *)user_data;
  GstSample *sample = NULL;
  GstBuffer *buffer = NULL;
  GstCaps *caps = NULL;
  GstMapInfo map = {0};
  gint width = 0;
  gint height = 0;
  gint frame_rate_numerator = 0;
  gint frame_rate_denominator = 0;
  gpointer codec_config = NULL;
  gsize codec_config_size = 0;

  g_signal_emit_by_name(object, "pull-sample", &sample);
  if (sample) {
    buffer = gst_sample_get_buffer(sample);
    if (buffer) {
      GstClockTime pts = GST_BUFFER_PTS(buffer);
      GstClockTime dts = GST_BUFFER_DTS(buffer);
      if (ctx->runningTimeSamples) {
        // Encoders may shift timestamps together with their output segment.
        // HLS needs the common input running-time domain for audio and video.
        const GstSegment *segment = gst_sample_get_segment(sample);
        if (segment && segment->format == GST_FORMAT_TIME) {
          pts = GST_CLOCK_TIME_IS_VALID(pts) ? gst_segment_to_running_time(segment, GST_FORMAT_TIME, pts) : GST_CLOCK_TIME_NONE;
          dts = GST_CLOCK_TIME_IS_VALID(dts) ? gst_segment_to_running_time(segment, GST_FORMAT_TIME, dts) : GST_CLOCK_TIME_NONE;
        } else {
          pts = GST_CLOCK_TIME_NONE;
          dts = GST_CLOCK_TIME_NONE;
        }
      }
      caps = gst_sample_get_caps(sample);
      if (caps && gst_caps_get_size(caps) > 0) {
        GstStructure *structure = gst_caps_get_structure(caps, 0);
        gst_structure_get_int(structure, "width", &width);
        gst_structure_get_int(structure, "height", &height);
        gst_structure_get_fraction(structure, "framerate", &frame_rate_numerator, &frame_rate_denominator);
        const GValue *codec_data = gst_structure_get_value(structure, "codec_data");
        if (codec_data != NULL && GST_VALUE_HOLDS_BUFFER(codec_data)) {
          GstBuffer *config_buffer = gst_value_get_buffer(codec_data);
          if (config_buffer != NULL) {
            gst_buffer_extract_dup(config_buffer, 0, gst_buffer_get_size(config_buffer), &codec_config, &codec_config_size);
          }
        }
      }

      if (!gst_buffer_map(buffer, &map, GST_MAP_READ)) {
        g_free(codec_config);
        gst_sample_unref(sample);
        return GST_FLOW_OK;
      }

      goHandlePipelineBuffer(ctx->pipelineId, map.data, (int)map.size,
        pts,
        GST_CLOCK_TIME_IS_VALID(pts),
        dts,
        GST_CLOCK_TIME_IS_VALID(dts),
        GST_BUFFER_DURATION(buffer),
        GST_BUFFER_FLAG_IS_SET(buffer, GST_BUFFER_FLAG_DELTA_UNIT),
        width,
        height,
        frame_rate_numerator,
        frame_rate_denominator,
        codec_config,
        (int)codec_config_size
      );
      gst_buffer_unmap(buffer, &map);
    }
    gst_sample_unref(sample);
  }

  return GST_FLOW_OK;
}

void gstreamer_pipeline_attach_appsink(GstPipelineCtx *ctx, char *sinkName) {
  ctx->appsink = gst_bin_get_by_name(GST_BIN(ctx->pipeline), sinkName);
  g_object_set(ctx->appsink, "emit-signals", TRUE, "sync", FALSE, NULL);
  g_signal_connect(ctx->appsink, "new-sample", G_CALLBACK(gstreamer_send_new_sample_handler), ctx);
}

void gstreamer_pipeline_attach_appsrc(GstPipelineCtx *ctx, char *srcName) {
  ctx->appsrc = gst_bin_get_by_name(GST_BIN(ctx->pipeline), srcName);
}

void gstreamer_pipeline_play(GstPipelineCtx *ctx) {
  gst_element_set_state(GST_ELEMENT(ctx->pipeline), GST_STATE_PLAYING);
}

void gstreamer_pipeline_pause(GstPipelineCtx *ctx) {
  gst_element_set_state(GST_ELEMENT(ctx->pipeline), GST_STATE_PAUSED);
}

void gstreamer_pipeline_destory(GstPipelineCtx *ctx) {
  // end appsrc, if exists
  if (ctx->appsrc) {
    gst_app_src_end_of_stream(GST_APP_SRC(ctx->appsrc));
  }

  // send pipeline eos
  gst_element_send_event(GST_ELEMENT(ctx->pipeline), gst_event_new_eos());

  // set null state
  gst_element_set_state(GST_ELEMENT(ctx->pipeline), GST_STATE_NULL);

  // the watch holds a reference to the bus, which would keep it and its
  // control sockets after the pipeline is gone, and it would call
  // gstreamer_bus_call with ctx after ctx is freed
  GstBus *bus = gst_pipeline_get_bus(GST_PIPELINE(ctx->pipeline));
  gst_bus_remove_watch(bus);
  gst_object_unref(bus);

  if (ctx->appsink) {
    gst_object_unref(ctx->appsink);
    ctx->appsink = NULL;
  }

  if (ctx->appsrc) {
    gst_object_unref(ctx->appsrc);
    ctx->appsrc = NULL;
  }

  gst_object_unref(ctx->pipeline);
}

void gstreamer_pipeline_push(GstPipelineCtx *ctx, void *buffer, int bufferLen) {
  if (ctx->appsrc != NULL) {
    gpointer p = g_memdup2(buffer, bufferLen);
    GstBuffer *buffer = gst_buffer_new_wrapped(p, bufferLen);
    gst_app_src_push_buffer(GST_APP_SRC(ctx->appsrc), buffer);
  }
}

gboolean gstreamer_pipeline_push_sample(
  GstPipelineCtx *ctx,
  void *data,
  int dataLen,
  guint64 pts,
  gboolean ptsValid,
  guint64 dts,
  gboolean dtsValid,
  guint64 duration,
  gboolean deltaUnit
) {
  if (ctx->appsrc == NULL) return FALSE;

  guint64 current_buffers = 0;
  guint64 maximum_buffers = 0;
  g_object_get(ctx->appsrc,
    "current-level-buffers", &current_buffers,
    "max-buffers", &maximum_buffers,
    NULL);
  if (maximum_buffers > 0 && current_buffers >= maximum_buffers) {
    return FALSE;
  }

  gpointer copy = g_memdup2(data, dataLen);
  GstBuffer *buffer = gst_buffer_new_wrapped(copy, dataLen);
  GST_BUFFER_PTS(buffer) = ptsValid ? pts : GST_CLOCK_TIME_NONE;
  GST_BUFFER_DTS(buffer) = dtsValid ? dts : GST_CLOCK_TIME_NONE;
  GST_BUFFER_DURATION(buffer) = duration > 0 ? duration : GST_CLOCK_TIME_NONE;
  if (deltaUnit) {
    GST_BUFFER_FLAG_SET(buffer, GST_BUFFER_FLAG_DELTA_UNIT);
  }
  return gst_app_src_push_buffer(GST_APP_SRC(ctx->appsrc), buffer) == GST_FLOW_OK;
}

gboolean gstreamer_pipeline_set_prop_int(GstPipelineCtx *ctx, char *binName, char *prop, gint value) {
  GstElement *el = gst_bin_get_by_name(GST_BIN(ctx->pipeline), binName);
  if (el == NULL) return FALSE;

  g_object_set(G_OBJECT(el),
    prop, value,
    NULL);

  gst_object_unref(el);
  return TRUE;
}

gboolean gstreamer_pipeline_set_caps_framerate(GstPipelineCtx *ctx, const gchar* binName, gint numerator, gint denominator) {
  GstElement *el = gst_bin_get_by_name(GST_BIN(ctx->pipeline), binName);
  if (el == NULL) return FALSE;

  GstCaps *caps = gst_caps_new_simple("video/x-raw",
    "framerate", GST_TYPE_FRACTION, numerator, denominator,
    NULL);

  g_object_set(G_OBJECT(el),
    "caps", caps,
    NULL);

  gst_caps_unref(caps);
  gst_object_unref(el);
  return TRUE;
}

gboolean gstreamer_pipeline_set_caps_resolution(GstPipelineCtx *ctx, const gchar* binName, gint width, gint height) {
  GstElement *el = gst_bin_get_by_name(GST_BIN(ctx->pipeline), binName);
  if (el == NULL) return FALSE;

  GstCaps *caps = gst_caps_new_simple("video/x-raw",
    "width", G_TYPE_INT, width,
    "height", G_TYPE_INT, height,
    NULL);

  g_object_set(G_OBJECT(el),
    "caps", caps,
    NULL);

  gst_caps_unref(caps);
  gst_object_unref(el);
  return TRUE;
}

gboolean gstreamer_pipeline_emit_video_keyframe(GstPipelineCtx *ctx) {
	GstClock *clock = gst_pipeline_get_clock(GST_PIPELINE(ctx->pipeline));
	gst_object_ref(clock);

	GstClockTime time = gst_clock_get_time(clock);
	GstClockTime now = time - gst_element_get_base_time(ctx->pipeline);
	gst_object_unref(clock);

	GstEvent *keyFrameEvent = gst_video_event_new_downstream_force_key_unit(now, time, now, TRUE, 0);
	return gst_element_send_event(GST_ELEMENT(ctx->pipeline), keyFrameEvent);
}
