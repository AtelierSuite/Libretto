using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;

namespace Libretto;

public static class Icons
{
    public const string Justify = "M2 3h12v1.2H2zM2 6.2h12v1.2H2zM2 9.4h12v1.2H2zM2 12.6h12v1.2H2z";

    public static Geometry Geometry(string data) => (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), data);

    public static UIElement Element(string icon, double size)
    {
        if (icon.Length == 1) return new FontIcon { Glyph = icon, FontSize = size };
        return new Viewbox { Width = size, Height = size, Child = new PathIcon { Data = Geometry(icon) } };
    }
}
