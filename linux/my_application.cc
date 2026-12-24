#include "my_application.h"

#include "tray_icon.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  gboolean disable_impeller;
};

static gboolean is_truthy_flag(const gchar* value) {
  if (value == nullptr || *value == '\0') {
    return FALSE;
  }
  return g_ascii_strcasecmp(value, "1") == 0 ||
         g_ascii_strcasecmp(value, "true") == 0 ||
         g_ascii_strcasecmp(value, "yes") == 0 ||
         g_ascii_strcasecmp(value, "on") == 0;
}

static gboolean is_falsy_flag(const gchar* value) {
  if (value == nullptr || *value == '\0') {
    return FALSE;
  }
  return g_ascii_strcasecmp(value, "0") == 0 ||
         g_ascii_strcasecmp(value, "false") == 0 ||
         g_ascii_strcasecmp(value, "no") == 0 ||
         g_ascii_strcasecmp(value, "off") == 0;
}

static void resolve_impeller_from_env(gboolean* disable_impeller,
                                      gboolean* override_requested) {
  *disable_impeller = FALSE;
  *override_requested = FALSE;

  const gchar* no_impeller_env = g_getenv("SERVERBOX_NO_IMPELLER");
  if (is_truthy_flag(no_impeller_env)) {
    *disable_impeller = TRUE;
    *override_requested = TRUE;
  } else if (is_falsy_flag(no_impeller_env)) {
    *disable_impeller = FALSE;
    *override_requested = TRUE;
  }

  // `SERVERBOX_IMPELLER` takes precedence over `SERVERBOX_NO_IMPELLER` so a
  // per-invocation `SERVERBOX_IMPELLER=1` can override a shell-wide opt-out.
  const gchar* impeller_env = g_getenv("SERVERBOX_IMPELLER");
  if (is_falsy_flag(impeller_env)) {
    *disable_impeller = TRUE;
    *override_requested = TRUE;
  } else if (is_truthy_flag(impeller_env)) {
    *disable_impeller = FALSE;
    *override_requested = TRUE;
  }
}

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Workaround for flutter/flutter#197519: on Wayland with Flutter 3.50+
// (FlViewRendererSubsurface), hiding and re-showing the window at the same
// size can leave the view blank/transparent because child subsurface geometry is
// not re-allocated. Queueing a resize across the view's widget tree on
// map-event forces GTK to re-allocate and re-commit the subsurface.
static void queue_resize_tree(GtkWidget* widget, gpointer) {
  gtk_widget_queue_resize(widget);
  if (GTK_IS_CONTAINER(widget)) {
    gtk_container_forall(GTK_CONTAINER(widget), queue_resize_tree, nullptr);
  }
}

static gboolean on_window_map_event(GtkWidget*,
                                    GdkEvent*,
                                    gpointer user_data) {
  if (GTK_IS_WIDGET(user_data)) {
    queue_resize_tree(GTK_WIDGET(user_data), nullptr);
  }
  return FALSE;
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    GtkWindow* existing = GTK_WINDOW(windows->data);
    gtk_widget_show(GTK_WIDGET(existing));
    gtk_window_deiconify(existing);
    gtk_window_present(existing);
    tray_icon_notify_open();
    return;
  }

  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Select an RGBA visual before realization so client-side shadows stay
  // transparent when the title bar is hidden on X11/XWayland.
  GdkScreen* screen = gtk_window_get_screen(window);
  GdkVisual* visual = gdk_screen_get_rgba_visual(screen);
  if (visual != nullptr && gdk_screen_is_composited(screen)) {
    gtk_widget_set_visual(GTK_WIDGET(window), visual);
  }

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "ServerBox");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "ServerBox");
  }

  gtk_window_set_default_size(window, 400, 777);
  gtk_widget_realize(GTK_WIDGET(window));

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);
  if (self->disable_impeller) {
    fl_dart_project_set_enable_impeller(project, FALSE);
  }

  FlView* view = fl_view_new(project);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
  g_signal_connect_object(window, "map-event",
                          G_CALLBACK(on_window_map_event), view,
                          static_cast<GConnectFlags>(0));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // After the view, because it owns the messenger the tray talks over.
  tray_icon_init(window, fl_engine_get_binary_messenger(fl_view_get_engine(view)));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument (binary name) and runner-only renderer flags.
  GPtrArray* forwarded = g_ptr_array_new();
  gboolean after_double_dash = FALSE;
  gboolean disable_impeller = FALSE;
  gboolean renderer_override_requested = FALSE;
  resolve_impeller_from_env(&disable_impeller, &renderer_override_requested);

  constexpr gchar kEnableImpellerPrefix[] = "--enable-impeller=";
  constexpr gsize kEnableImpellerPrefixLen = sizeof(kEnableImpellerPrefix) - 1;

  if (arguments != nullptr && *arguments != nullptr && **arguments != nullptr) {
    for (gchar** arg = *arguments + 1; *arg != nullptr; ++arg) {
      if (!after_double_dash) {
        if (g_strcmp0(*arg, "--") == 0) {
          after_double_dash = TRUE;
          g_ptr_array_add(forwarded, g_strdup(*arg));
          continue;
        }
        if (g_strcmp0(*arg, "--no-impeller") == 0 ||
            g_strcmp0(*arg, "--no-enable-impeller") == 0) {
          disable_impeller = TRUE;
          renderer_override_requested = TRUE;
          continue;
        }
        if (g_strcmp0(*arg, "--enable-impeller") == 0) {
          disable_impeller = FALSE;
          renderer_override_requested = TRUE;
          continue;
        }
        if (g_str_has_prefix(*arg, kEnableImpellerPrefix)) {
          const gchar* value = *arg + kEnableImpellerPrefixLen;
          if (is_falsy_flag(value)) {
            disable_impeller = TRUE;
            renderer_override_requested = TRUE;
            continue;
          }
          if (is_truthy_flag(value)) {
            disable_impeller = FALSE;
            renderer_override_requested = TRUE;
            continue;
          }
        }
      }
      g_ptr_array_add(forwarded, g_strdup(*arg));
    }
  }
  g_ptr_array_add(forwarded, nullptr);
  self->disable_impeller = disable_impeller;
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  self->dart_entrypoint_arguments =
      reinterpret_cast<char**>(g_ptr_array_free(forwarded, FALSE));

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  if (renderer_override_requested && g_application_get_is_remote(application)) {
    g_warning(
        "Another ServerBox instance is already running; quit it before "
        "changing the Impeller renderer setting.");
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
#if GLIB_CHECK_VERSION(2, 74, 0)
  constexpr GApplicationFlags kAppFlags = G_APPLICATION_DEFAULT_FLAGS;
#else
  constexpr GApplicationFlags kAppFlags = G_APPLICATION_FLAGS_NONE;
#endif
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", kAppFlags,
                                     nullptr));
}
