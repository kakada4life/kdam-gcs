#include "my_application.h"

int main(int argc, char** argv) {
  // Dark window frame to match the GCS theme (unless the user set GTK_THEME).
  g_setenv("GTK_THEME", g_file_test("/usr/share/themes/Yaru-dark", G_FILE_TEST_IS_DIR)
                            ? "Yaru-dark" : "Adwaita:dark", FALSE);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
