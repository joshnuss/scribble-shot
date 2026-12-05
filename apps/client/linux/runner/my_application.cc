#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  gchar* pending_capture;
  gboolean dart_ready;
  gboolean window_hidden;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  if (!self->window_hidden) {
    gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  }
}

static void window_method(FlMethodChannel* channel, FlMethodCall* call,
                          gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  GtkWindow* window = GTK_WINDOW(
      gtk_application_get_windows(GTK_APPLICATION(self))->data);
  const gchar* method = fl_method_call_get_name(call);
  if (g_str_equal(method, "ready")) {
    self->dart_ready = TRUE;
    g_autoptr(FlValue) mode = self->pending_capture == nullptr
        ? fl_value_new_null() : fl_value_new_string(self->pending_capture);
    fl_method_call_respond_success(call, mode, nullptr);
    g_clear_pointer(&self->pending_capture, g_free);
    return;
  } else if (g_str_equal(method, "capture") || g_str_equal(method, "editor")) {
    const bool capture = g_str_equal(method, "capture");
    gtk_window_unmaximize(window);
    gtk_widget_set_size_request(GTK_WIDGET(window), capture ? 520 : 720,
                                capture ? 440 : 480);
    gtk_window_set_resizable(window, !capture);
    gtk_window_resize(window, capture ? 520 : 1080, capture ? 440 : 720);
  } else if (g_str_equal(method, "hide")) {
    self->window_hidden = TRUE;
    gtk_widget_hide(GTK_WIDGET(window));
  } else if (g_str_equal(method, "show")) {
    self->window_hidden = FALSE;
    gtk_window_deiconify(window);
    gtk_window_present(window);
  } else if (g_str_equal(method, "minimize")) {
    gtk_window_iconify(window);
  } else if (g_str_equal(method, "maximize")) {
    if (gdk_window_get_state(gtk_widget_get_window(GTK_WIDGET(window))) & GDK_WINDOW_STATE_MAXIMIZED) {
      gtk_window_unmaximize(window);
    } else {
      gtk_window_maximize(window);
    }
  } else if (g_str_equal(method, "drag")) {
    GdkDevice* pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(gtk_widget_get_display(GTK_WIDGET(window))));
    gint x, y;
    gdk_device_get_position(pointer, nullptr, &x, &y);
    gtk_window_begin_move_drag(window, 1, x, y, GDK_CURRENT_TIME);
  } else if (g_str_equal(method, "close")) {
    gtk_window_close(window);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    GtkWindow* window = GTK_WINDOW(windows->data);
    FlMethodChannel* channel = FL_METHOD_CHANNEL(
        g_object_get_data(G_OBJECT(window), "window-channel"));
    fl_method_channel_invoke_method(channel, "showCapture", nullptr, nullptr,
                                   nullptr, nullptr);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 520, 440);
  gtk_window_set_position(window, GTK_WIN_POS_CENTER);
  gtk_window_set_decorated(window, FALSE);
  gtk_window_set_resizable(window, FALSE);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "ScribbleShot");

  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (executable != nullptr) {
    g_autofree gchar* directory = g_path_get_dirname(executable);
    g_autofree gchar* icon = g_build_filename(directory, "data", "scribbleshot.png", nullptr);
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "com.scribbleshot/window", FL_METHOD_CODEC(codec));
  g_object_set_data_full(G_OBJECT(window), "window-channel",
                        g_object_ref(channel), g_object_unref);
  fl_method_channel_set_method_call_handler(channel, window_method,
                                            self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// GApplication forwards subsequent invocations to the existing process.
static int my_application_command_line(GApplication* application,
                                      GApplicationCommandLine* command_line) {
  MyApplication* self = MY_APPLICATION(application);
  int argc;
  g_auto(GStrv) argv = g_application_command_line_get_arguments(command_line, &argc);
  const gchar* mode = nullptr;
  if (argc == 3 && g_str_equal(argv[1], "screenshot")) {
    if (g_str_equal(argv[2], "screen") || g_str_equal(argv[2], "window")) {
      mode = argv[2];
    } else if (g_str_equal(argv[2], "selection")) {
      mode = "region";
    }
  }
  if (argc != 1 && mode == nullptr) {
    g_application_command_line_printerr(command_line,
        "Usage: %s [screenshot screen|window|selection]\n", argv[0]);
    return 2;
  }

  if (mode == nullptr ||
      gtk_application_get_windows(GTK_APPLICATION(application)) == nullptr) {
    g_application_activate(application);
  }
  if (mode != nullptr) {
    if (self->dart_ready) {
      GtkWindow* window = GTK_WINDOW(
          gtk_application_get_windows(GTK_APPLICATION(application))->data);
      FlMethodChannel* channel = FL_METHOD_CHANNEL(
          g_object_get_data(G_OBJECT(window), "window-channel"));
      g_autoptr(FlValue) value = fl_value_new_string(mode);
      fl_method_channel_invoke_method(channel, "capture", value, nullptr,
                                     nullptr, nullptr);
    } else {
      g_free(self->pending_capture);
      self->pending_capture = g_strdup(mode);
    }
  }
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->pending_capture, g_free);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE, nullptr));
}
