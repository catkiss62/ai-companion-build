package dev.littlewhale.ar;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.InsetDrawable;
import android.graphics.drawable.RippleDrawable;
import android.graphics.drawable.StateListDrawable;
import android.view.View;
import android.view.ViewGroup;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckedTextView;
import android.widget.LinearLayout;
import android.widget.TextView;

/** Native and embedded AR use the same palette as the Flutter host. Keep the
 * public runtime independent of generated resources for the EasyAR build. */
public final class CompanionArStyle {
    private final Activity activity;
    private final SharedPreferences theme;

    CompanionArStyle(Activity activity) {
        this.activity = activity;
        theme = activity.getSharedPreferences("companion_ar_theme", Activity.MODE_PRIVATE);
    }

    int color(String key) {
        int fallback;
        switch (key) {
            case "surface": fallback = 0xff15131e; break;
            case "secondaryText": fallback = 0xffc4bed3; break;
            case "primary": fallback = 0xffd3b6ff; break;
            case "onPrimary": fallback = 0xff302041; break;
            case "tonal": fallback = 0xff413553; break;
            case "onTonal": fallback = 0xffeadaff; break;
            default: fallback = 0xfff5f1fc;
        }
        return theme.getInt(key, fallback);
    }

    private int dp(int amount) {
        return Math.round(amount * activity.getResources().getDisplayMetrics().density);
    }

    private static int alpha(int color, int opacity) {
        return (color & 0x00ffffff) | (opacity << 24);
    }

    private int blend(String base, String overlay, float tint) {
        int a = color(base), b = color(overlay);
        return Color.rgb(
            Math.round(Color.red(a) * (1 - tint) + Color.red(b) * tint),
            Math.round(Color.green(a) * (1 - tint) + Color.green(b) * tint),
            Math.round(Color.blue(a) * (1 - tint) + Color.blue(b) * tint));
    }

    private GradientDrawable panelShape(int start, int end, int radius, int line) {
        GradientDrawable shape = new GradientDrawable(
            GradientDrawable.Orientation.TL_BR, new int[]{start, end});
        shape.setCornerRadius(dp(radius));
        if (line != 0) shape.setStroke(Math.max(1, Math.round(dp(1) * .7f)), line);
        return shape;
    }

    void panel(View root, Button primary) {
        // The private engine supplies only its bottom bar. All other engines
        // supply the vertical page. Leave camera, WebView and input bounds alone.
        boolean overlay = primary == null;
        int surface = color("surface");
        root.setBackground(panelShape(
            alpha(blend("surface", "tonal", .35f), overlay ? 243 : 255),
            alpha(surface, overlay ? 247 : 255), 0, 0));
        activity.getWindow().setStatusBarColor(surface);
        activity.getWindow().setNavigationBarColor(surface);
        if (overlay) root.setPadding(dp(10), dp(5), dp(10), dp(5));
        if (root instanceof LinearLayout) styleRow((LinearLayout) root, primary);
    }

    private void styleRow(LinearLayout row, Button primary) {
        boolean full = row.getOrientation() == LinearLayout.VERTICAL;
        for (int i = 0; i < row.getChildCount(); i++) {
            View child = row.getChildAt(i);
            if (child instanceof Button) {
                styleButton((Button) child, child == primary, full);
            } else if (child instanceof TextView) {
                TextView status = (TextView) child;
                status.setTextColor(color("secondaryText"));
                status.setTextSize(14);
                status.setLineSpacing(dp(2), 1f);
                status.setPadding(dp(full ? 17 : 4), dp(6), dp(10), dp(6));
            } else if (child instanceof LinearLayout) {
                styleRow((LinearLayout) child, primary);
            }
        }
    }

    private void styleButton(Button button, boolean filled, boolean full) {
        int fg = color(filled ? "onPrimary" : "onTonal");
        int line = alpha(color("primary"), 53);
        GradientDrawable active = filled
            ? panelShape(blend("primary", "text", .22f), color("primary"), 22, 0)
            : panelShape(blend("surface", "tonal", .77f),
                blend("surface", "tonal", .45f), 17, line);
        int muted = blend("surface", "tonal", .35f);
        int[] disabled = {-android.R.attr.state_enabled};
        StateListDrawable states = new StateListDrawable();
        states.addState(disabled, panelShape(muted, muted, 22, alpha(color("primary"), 27)));
        states.addState(new int[0], active);
        RippleDrawable ripple = new RippleDrawable(
            ColorStateList.valueOf(alpha(fg, 47)), states, null);
        int gap = dp(full ? 14 : 4);
        button.setBackgroundTintList(null);
        button.setStateListAnimator(null);
        button.setElevation(0);
        button.setBackground(new InsetDrawable(ripple, gap, dp(4), gap, dp(4)));
        button.setPadding(gap + dp(12), dp(9), gap + dp(12), dp(9));
        button.setTextColor(new ColorStateList(new int[][]{disabled, {}},
            new int[]{color("secondaryText"), fg}));
        button.setAllCaps(false);
        button.setTextSize(14);
        button.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        button.setMinHeight(dp(52));
        button.setMinimumHeight(dp(52));
        if (filled && !full) {
            // Keep enough space for the live tracking hint at large text sizes.
            button.setMaxWidth(activity.getResources().getDisplayMetrics().widthPixels / 2);
        }
    }

    private ArrayAdapter<CharSequence> entries(CharSequence[] labels, boolean choice) {
        int row = choice ? android.R.layout.select_dialog_singlechoice
                         : android.R.layout.select_dialog_item;
        return new ArrayAdapter<CharSequence>(activity, row, android.R.id.text1, labels) {
            @Override public View getView(int position, View convert, ViewGroup parent) {
                View view = super.getView(position, convert, parent);
                TextView text = view.findViewById(android.R.id.text1);
                text.setTextColor(color("text"));
                text.setTextSize(15);
                text.setMinHeight(dp(50));
                if (text instanceof CheckedTextView) {
                    ((CheckedTextView) text).setCheckMarkTintList(
                        ColorStateList.valueOf(color("primary")));
                }
                return view;
            }
        };
    }

    AlertDialog.Builder dialog() {
        return new AlertDialog.Builder(activity) {
            @Override public AlertDialog.Builder setTitle(CharSequence title) {
                TextView heading = new TextView(activity);
                heading.setText(title);
                heading.setTextColor(color("text"));
                heading.setTextSize(19);
                heading.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
                heading.setPadding(dp(24), dp(22), dp(24), dp(12));
                heading.setAccessibilityHeading(true);
                return setCustomTitle(heading);
            }

            @Override public AlertDialog.Builder setItems(CharSequence[] items,
                                                            DialogInterface.OnClickListener listener) {
                return setAdapter(entries(items, false), listener);
            }

            @Override public AlertDialog.Builder setSingleChoiceItems(CharSequence[] items,
                    int checked, DialogInterface.OnClickListener listener) {
                return super.setSingleChoiceItems(entries(items, true), checked, listener);
            }

            @Override public AlertDialog show() {
                AlertDialog dialog = super.show();
                GradientDrawable panel = panelShape(
                    blend("surface", "tonal", .5f), blend("surface", "tonal", .23f),
                    24, alpha(color("primary"), 43));
                dialog.getWindow().setBackgroundDrawable(new InsetDrawable(panel, dp(12)));
                TextView message = dialog.findViewById(android.R.id.message);
                if (message != null) {
                    message.setTextColor(color("secondaryText"));
                    message.setLineSpacing(dp(4), 1f);
                }
                for (int which : new int[]{-1, -2, -3}) {
                    Button button = dialog.getButton(which);
                    if (button == null) continue;
                    button.setAllCaps(false);
                    button.setTextColor(color("primary"));
                    button.setBackground(new RippleDrawable(
                        ColorStateList.valueOf(alpha(color("primary"), 44)),
                        null, panelShape(Color.WHITE, Color.WHITE, 16, 0)));
                }
                return dialog;
            }
        };
    }
}
