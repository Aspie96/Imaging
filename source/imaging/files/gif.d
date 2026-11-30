/**
 * This module provides a codec for the Graphics Interchange Format.
 *
 * See_Also:
 *     [GIF 87a Specification](https://www.w3.org/Graphics/GIF/spec-gif87.txt),
 *     [GIF 89a Specificationn](https://www.w3.org/Graphics/GIF/spec-gif89a.txt),
 *     [LZW and GIF explained](https://www.eecis.udel.edu/~amer/CISC651/lzw.and.gif.explained.html)
 *     [Project: What's In A GIF](https://www.matthewflickinger.com/lab/whatsinagif/)
 *     [High speed data compression and decompression apparatus and method](https://patents.google.com/patent/US4558302)
 *     [A Technique for High-Performance Data Compression](https://courses.cs.duke.edu/spring03/cps296.5/papers/welch_1984_technique_for.pdf)
 *
 * Copyright: Copyright (C) 2026 Valentino Giudice
 * License: BSL-1.0
 * Authors: [Valentino Giudice](https://www.functorfault.net/)
 */

module imaging.files.gif;

import imaging : alwaysOpaque, Bitmap, bpp, Color, indexed, getPixelDataSize,
    PixelFormat, Rectangle;
import imaging.extra : Animation;
import imaging.files : ImageFormat, AnimatedImageFormat, AnimatedImageLoader,
    leConv, ImageInfo, LoadState;
import std.math.operations : isClose;
import std.math.rounding : ceil, round;
import std.algorithm.comparison : max, min;
import std.algorithm.iteration : filter;
import std.algorithm.searching : all, any, canFind, count, countUntil;
import std.array : array;
import std.exception : enforce;
import std.stdio : File, SEEK_CUR;
import std.typecons : Nullable, nullable;
import std.zlib : compress;

private enum GifSpec
{
    GIF87a,
    GIF89a
}

private struct ScreenDescriptor
{
align(1):
    ushort width;
    ushort height;
    ubyte packed;
    ubyte background;
    ubyte pixelRatio;

    bool globalPalette()
    {
        return this.packed >> 7;
    }

    void globalPalette(bool globalPalette)
    {
        this.packed &= ~(1 << 7);
        this.packed |= globalPalette << 7;
    }

    ubyte colRes()
    {
        return (this.packed >> 4 & 0b111) + 1;
    }

    void colRes(ubyte colRes)
    in (1 <= colRes && colRes <= 8)
    {
        this.packed &= ~0b111 << 4;
        this.packed |= (colRes - 1) << 4;
    }

    bool sorted()
    {
        return this.packed >> 3 & 1;
    }

    ubyte bpp()
    {
        return (this.packed & 0b111) + 1;
    }

    void bpp(ubyte bpp)
    in (1 <= bpp && bpp <= 8)
    {
        this.packed &= ~0b111;
        this.packed |= bpp - 1;
    }

    bool valid(GifSpec spec)
    {
        if (spec == GifSpec.GIF87a)
        {
            return this.width != 0 && this.height != 0 && !this.sorted() && this.pixelRatio == 0;
        }
        return this.width != 0 && this.height != 0;
    }
}

private struct ImageDescriptor
{
align(1):
    ushort left;
    ushort top;
    ushort width;
    ushort height;
    ubyte packed;

    bool localPalette()
    {
        return this.packed >> 7;
    }

    void localPalette(bool localPalette)
    {
        this.packed &= ~(1 << 7);
        this.packed |= localPalette << 7;
    }

    bool interlaced()
    {
        return this.packed >> 6 & 1;
    }

    bool sorted()
    {
        return this.packed >> 5 & 1;
    }

    ubyte bpp()
    {
        return (this.packed & 0b111) + 1;
    }

    void bpp(ubyte bpp)
    in (1 <= bpp && bpp <= 8)
    {
        this.packed &= ~0b111;
        this.packed |= bpp - 1;
    }

    bool valid(GifSpec spec)
    {
        if (spec == GifSpec.GIF87a)
        {
            return this.width != 0 && this.height != 0 && (this.packed >> 3 & 0b111) == 0;
        }
        return this.width != 0 && this.height != 0 && (this.packed >> 3 & 0b11) == 0;
    }
}

private enum DisposalMethod
{
    NotSpecified,
    DoNotDispose,
    RestoreBackground,
    RestorePrevious
}

private struct GraphicControl
{
align(1):
    ubyte packed;
    ushort delayTime;
    ubyte transparent;

    DisposalMethod disposalMethod()
    {
        return cast(DisposalMethod)(this.packed >> 2 & 0b111);
    }

    void disposalMethod(DisposalMethod disposalMethod)
    {
        this.packed &= ~(0b111 << 2);
        this.packed |= disposalMethod << 2;
    }

    bool userInput()
    {
        return this.packed >> 1 & 1;
    }

    bool transparency()
    {
        return this.packed & 1;
    }

    void transparency(bool transparency)
    {
        this.packed &= ~1;
        this.packed |= transparency;
    }

    bool valid()
    {
        return this.packed >> 5 && (this.packed >> 2 & 0b111) < 4;
    }
}

private struct TableEntry
{
    ushort prefix;
    ushort k;
    uint length;
}

// Finds the log base 2 of an N-bit integer in O(lg(N)) operations with multiply and lookup: https://graphics.stanford.edu/~seander/bithacks.html#IntegerLogDeBruijn
private uint next2Power(uint v)
{
    v--;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    v++;
    return v;
}

// https://graphics.stanford.edu/~seander/bithacks.html#ZerosOnRightParallel
private int rightZeros(uint v)
{
    uint c = 32;
    v &= -(cast(int) v);
    if (v)
        c--;
    if (v & 0x0000FFFF)
        c -= 16;
    if (v & 0x00FF00FF)
        c -= 8;
    if (v & 0x0F0F0F0F)
        c -= 4;
    if (v & 0x33333333)
        c -= 2;
    if (v & 0x55555555)
        c -= 1;
    return c;
}

private ushort readCode(const ubyte[] codeStream, ubyte compressionSize, uint bitIndex)
{
    uint byteIndex = bitIndex >> 3;
    uint v = codeStream[byteIndex + 2] << 16 | codeStream[byteIndex + 1] << 8
        | codeStream[byteIndex];
    ushort code = v >> (bitIndex & 0b111) & 0xFFFF >> (16 - compressionSize);
    return code;
}

private void writeCode(ubyte[] codeStream, ushort code, uint bitIndex)
{
    uint byteIndex = bitIndex >> 3;
    uint v = code;
    v <<= bitIndex & 0b111;
    codeStream[byteIndex] |= v;
    codeStream[byteIndex + 1] |= v >> 8;
    codeStream[byteIndex + 2] |= v >> 16;
}

@safe private pure immutable(Color)[] filterPalette(immutable Color[] palette,
        size_t transparentIndex) nothrow
{
    return array(filter!(c => c.a == 255)(palette[0 .. transparentIndex]))
        ~ palette[transparentIndex] ~ array(
                filter!(c => c.a == 255)(palette[transparentIndex + 1 .. $]));
}

/**
 * Represents an image loader for a file in the Graphics Interchange Format.
 *
 * For a non-animated GIF file, it will load a one-frame animation with a duration of 0 seconds.
 */
public final class GifLoader : AnimatedImageLoader
{
    private File _fp;
    private LoadState _state;
    private GifSpec _spec;
    private ushort _width;
    private ushort _height;
    private ubyte _background;
    private Color _backgroundColor;
    private int _globalBpp;
    private Color[] _globalPaletteOpaque;
    private Color[] _globalPalette;
    private Color[] _localPalette;
    private int _length;
    private bool _gcSeen;
    private bool _netscapeSeen;
    private ushort _plays;
    private int _imageIndex;
    private bool[] _wholeImage;
    private Bitmap _prev;
    private int _maxPrevColorIndex;
    private ImageDescriptor _imgDesc;
    private int _localBpp;
    private Nullable!GraphicControl _control;
    private PixelFormat _subImgPixelFormat;
    private PixelFormat _pixelFormat;

    private bool processExtensionBlocks(out ubyte introducer, ref int maxChunks)
    {
        bool loop = true;
        while (loop)
        {
            if (maxChunks == 0)
            {
                return false;
            }
            maxChunks--;
            if (this._fp.rawRead((&introducer)[0 .. 1]).length != 1)
            {
                return false;
            }
            if (introducer == '!')
            {
                ubyte label;
                if (this._fp.rawRead((&label)[0 .. 1]).length != 1)
                {
                    return false;
                }
                bool processed = false;
                ubyte byteCount;
                if (this._spec == GifSpec.GIF89a)
                {
                    if (label == 0xF9)
                    {
                        if (this._gcSeen)
                        {
                            return false;
                        }
                        this._gcSeen = true;
                        processed = true;
                        if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                        {
                            return false;
                        }
                        if (byteCount != 4)
                        {
                            return false;
                        }
                        GraphicControl control;
                        if (this._fp.rawRead((&control)[0 .. 1]).length != 1)
                        {
                            return false;
                        }
                        control = leConv(control);
                        this._control = nullable(control);
                        if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                        {
                            return false;
                        }
                        if (byteCount != 0)
                        {
                            return false;
                        }
                    }
                    else if (label == 0xFF)
                    {
                        processed = true;
                        if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                        {
                            return false;
                        }
                        if (byteCount == 11)
                        {
                            char[11] applicationIdentifier;
                            if (this._fp.rawRead(applicationIdentifier).length != 11)
                            {
                                return false;
                            }
                            if (applicationIdentifier == "NETSCAPE2.0")
                            {
                                if (this._netscapeSeen)
                                {
                                    return false;
                                }
                                this._netscapeSeen = true;
                                if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                                {
                                    return false;
                                }
                                if (byteCount != 3)
                                {
                                    return false;
                                }
                                ubyte one;
                                if (this._fp.rawRead((&one)[0 .. 1]).length != 1)
                                {
                                    return false;
                                }
                                if (one != 1)
                                {
                                    return false;
                                }
                                if (this._fp.rawRead((&this._plays)[0 .. 1]).length != 1)
                                {
                                    return false;
                                }
                                this._plays = leConv(this._plays);
                                if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                                {
                                    return false;
                                }
                                if (byteCount != 0)
                                {
                                    return false;
                                }
                            }
                        }
                    }
                }
                if (!processed)
                {
                    do
                    {
                        if (maxChunks == 0)
                        {
                            return false;
                        }
                        maxChunks--;
                        if (this._fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                        {
                            return false;
                        }
                        ulong p = this._fp.tell;
                        this._fp.seek(byteCount, SEEK_CUR);
                        if (this._fp.tell - byteCount != p)
                        {
                            return false;
                        }
                    }
                    while (byteCount != 0);
                }
            }
            else
            {
                loop = false;
            }
        }
        return true;
    }

    /**
     * Creates an image loader for a file in the Graphics Interchange Format.
     * Calling this constructor performs read operations and advances the file pointer.
     *
     * Params:
     *     fp =
     *         The file pointer to be used.
     *         It must be open for binary read.
     *     maxChunks =
     *         The maximum amount of chunks to be read from the file.
     *         If the file has more chunks, it will be deemed to be invalid.
     */
    public this(ref File fp, int maxChunks = 8192)
    {
        this._fp = fp;
        this._state = LoadState.Invalid;
        ubyte[6] signature;
        if (fp.rawRead(signature).length != 6)
        {
            return this.end();
        }
        if (signature == "GIF87a")
        {
            this._spec = GifSpec.GIF87a;
        }
        else if (signature == "GIF89a")
        {
            this._spec = GifSpec.GIF89a;
        }
        else
        {
            return this.end();
        }
        ScreenDescriptor scrDesc;
        if (fp.rawRead((&scrDesc)[0 .. 1]).length != 1)
        {
            return this.end();
        }
        scrDesc = leConv(scrDesc);
        if (!scrDesc.valid(this._spec))
        {
            return this.end();
        }
        this._width = scrDesc.width;
        this._height = scrDesc.height;
        this._globalBpp = scrDesc.bpp();
        if (scrDesc.globalPalette())
        {
            if (maxChunks == 0)
            {
                return this.end();
            }
            maxChunks--;
            ubyte[3][] globalRgb = new ubyte[3][1 << this._globalBpp];
            if (fp.rawRead(globalRgb).length != globalRgb.length)
            {
                return this.end();
            }
            this._background = scrDesc.background;
            if (this._background >= globalRgb.length)
            {
                return this.end();
            }
            this._globalPaletteOpaque = new Color[globalRgb.length];
            for (int i = 0; i < globalRgb.length; i++)
            {
                this._globalPaletteOpaque[i] = Color(globalRgb[i][0],
                        globalRgb[i][1], globalRgb[i][2]);
            }
            this._backgroundColor = this._globalPaletteOpaque[this._background];
            this._globalPalette = this._globalPaletteOpaque;
        }
        else
        {
            this._globalPaletteOpaque = [];
            this._globalPalette = [];
        }
        ulong pos = fp.tell();
        this._length = 0;
        bool loop = true;
        this._netscapeSeen = false;
        this._wholeImage = [];
        while (loop)
        {
            ubyte introducer;
            this._gcSeen = false;
            if (!this.processExtensionBlocks(introducer, maxChunks))
            {
                return this.end();
            }
            if (introducer == ',')
            {
                this._length++;
                ImageDescriptor imgDesc;
                if (fp.rawRead((&imgDesc)[0 .. 1]).length != 1)
                {
                    return this.end();
                }
                imgDesc = leConv(imgDesc);
                if (!imgDesc.valid(this._spec))
                {
                    return this.end();
                }
                bool wholeImage = imgDesc.left == 0 && imgDesc.width == this._width
                    && imgDesc.top == 0 && imgDesc.height == this._height;
                this._wholeImage ~= wholeImage;
                ulong p;
                if (imgDesc.localPalette())
                {
                    if (maxChunks == 0)
                    {
                        return this.end();
                    }
                    maxChunks--;
                    p = fp.tell;
                    uint byteCount = (1 << imgDesc.bpp) * 3;
                    fp.seek(byteCount, SEEK_CUR);
                    if (fp.tell - byteCount != p)
                    {
                        return this.end();
                    }
                }
                p = fp.tell;
                fp.seek(1, SEEK_CUR);
                if (fp.tell - 1 != p)
                {
                    return this.end();
                }
                ubyte byteCount;
                do
                {
                    if (maxChunks == 0)
                    {
                        return this.end();
                    }
                    maxChunks--;
                    if (fp.rawRead((&byteCount)[0 .. 1]).length != 1)
                    {
                        return this.end();
                    }
                    p = fp.tell;
                    fp.seek(byteCount, SEEK_CUR);
                    if (fp.tell - byteCount != p)
                    {
                        return this.end();
                    }
                }
                while (byteCount != 0);
            }
            else if (introducer == ';')
            {
                if (this._gcSeen)
                {
                    return this.end();
                }
                loop = false;
            }
            else
            {
                return this.end();
            }
        }
        if (this._length == 0)
        {
            return this.end();
        }
        this._netscapeSeen = false;
        fp.seek(pos);
        this._imageIndex = 0;
        this._state = LoadState.BeforeInfo;
    }

    /// The instance of the [GifFormat] singleton class.
    @property @safe public GifFormat format() const nothrow
    {
        return GifFormat.instance();
    }

    /// The current state of the loader.
    @nogc @property @safe public LoadState state() const nothrow
    {
        return this._state;
    }

    /// The number of frames in the animation.
    /// Always 1 if the file is actually a non-animated GIF file.
    @nogc @property @safe public pure int length() const nothrow
    {
        return this._length;
    }

    /// The width of the frames in the file.
    @nogc @property @safe public pure int width() const nothrow
    {
        return this._width;
    }

    /// The height of the frames in the file.
    @nogc @property @safe public pure int height() const nothrow
    {
        return this._height;
    }

    /// The duration of the last frame whose information has been read, in seconds.
    @nogc @property @safe public pure double duration() const nothrow
    {
        if (this._spec == GifSpec.GIF87a)
        {
            return 0;
        }
        if (this._control.isNull)
        {
            return 0;
        }
        return this._control.get.delayTime / 100.0;
    }

    private void end()
    {
        this._globalPaletteOpaque = [];
        this._globalPalette = [];
        this._localPalette = [];
        this._prev = null;
    }

    private T end(T)(T val)
    {
        this.end();
        return val;
    }

    /**
     * Tries to read information about the next frame in the file.
     * The [state] property must be equal to either [LoadState.BeforeInfo] or [LoadState.BeforeImage].
     * The function sets it to a value representing the new state of the loader.
     *
     * Returns:
     *     An [ImageInfo] instance if data is read correctly from the file.
     *     In this case the [state] property is set to [LoadState.BeforeImage].
     *     A null value if invalid data is encountered or the file contains no more frames.
     *     In this case the [state] property is set to either [LoadState.Invalid] or [LoadState.End].
     */
    public Nullable!ImageInfo nextInfo()
    in (this.state == LoadState.BeforeInfo || this.state == LoadState.BeforeImage)
    {
        this._state = LoadState.Invalid;
        this._control = Nullable!GraphicControl();
        ubyte introducer;
        this._gcSeen = false;
        int maxChunks = -1;
        this.processExtensionBlocks(introducer, maxChunks);
        assert(introducer == ',');
        Nullable!ImageInfo res = Nullable!ImageInfo();
        if (this._fp.rawRead((&this._imgDesc)[0 .. 1]).length != 1)
        {
            return this.end(res);
        }
        this._imgDesc = leConv(this._imgDesc);
        assert(this._imgDesc.valid(this._spec));
        if (this._imgDesc.left + this._imgDesc.width > this._width)
        {
            return this.end(res);
        }
        if (this._imgDesc.top + this._imgDesc.height > this._height)
        {
            return this.end(res);
        }
        bool wholeImage = this._imgDesc.left == 0 && this._imgDesc.width == this._width
            && this._imgDesc.top == 0 && this._imgDesc.height == this._height;
        if (this._globalPalette == [] && !(wholeImage && this._imgDesc.localPalette()))
        {
            return this.end(res);
        }
        if (this._imgDesc.localPalette())
        {
            this._localBpp = this._imgDesc.bpp();
        }
        else
        {
            this._localBpp = this._globalBpp;
        }
        Color[] localPalette;
        if (this._imgDesc.localPalette())
        {
            ubyte[3][] localRgb;
            localRgb = new ubyte[3][1 << this._localBpp];
            if (this._fp.rawRead(localRgb).length != localRgb.length)
            {
                return this.end(res);
            }
            localPalette = new Color[localRgb.length];
            for (int i = 0; i < localPalette.length; i++)
            {
                localPalette[i] = Color(localRgb[i][0], localRgb[i][1], localRgb[i][2]);
            }
        }
        else
        {
            assert(this._globalPaletteOpaque != []);
            localPalette = this._globalPaletteOpaque;
        }
        if (!this._control.isNull && this._control.get.transparency())
        {
            ubyte transparentIndex = this._control.get.transparent;
            if (transparentIndex >= localPalette.length)
            {
                return this.end(res);
            }
            if (this._imgDesc.localPalette())
            {
                localPalette[transparentIndex].a = 0;
            }
            else
            {
                if (this._imageIndex == 0)
                {
                    this._globalPalette = this._globalPaletteOpaque.dup;
                    this._background = transparentIndex;
                    this._globalPalette[transparentIndex].a = 0;
                    this._backgroundColor = this._globalPalette[transparentIndex];
                    localPalette = this._globalPalette;
                }
                else if (this._globalPalette[transparentIndex].a == 0)
                {
                    localPalette = this._globalPalette;
                }
                else
                {
                    localPalette = this._globalPalette.dup;
                    localPalette[transparentIndex].a = 0;
                }
            }
        }
        if (this._localBpp == 1)
        {
            this._subImgPixelFormat = PixelFormat.Format1bppIndexed;
        }
        else if (this._localBpp <= 4)
        {
            this._subImgPixelFormat = PixelFormat.Format4bppIndexed;
        }
        else
        {
            this._subImgPixelFormat = PixelFormat.Format8bppIndexed;
        }
        if (!wholeImage && any!(c => !canFind(this._localPalette, c))(localPalette))
        {
            if (!this._control.get.transparency() && this._prev.opaque())
            {
                this._pixelFormat = PixelFormat.Format24bppRgb;
            }
            else
            {
                this._pixelFormat = PixelFormat.Format32bppRgba;
            }
        }
        else if (wholeImage || this._pixelFormat.indexed)
        {
            this._pixelFormat = this._subImgPixelFormat;
        }
        if (localPalette.ptr != this._localPalette.ptr)
        {
            this._localPalette = localPalette;
        }
        this._state = LoadState.BeforeImage;
        res = nullable(ImageInfo(GifFormat.instance(), this._width,
                this._height, this._pixelFormat));
        return res;
    }

    private void setPixel(ubyte[] data, size_t stride, uint pixelIndex, short colorIndex)
    in
    {
        assert(pixelIndex <= (cast(uint) this._imgDesc.width) * this._imgDesc.height);
        assert(colorIndex < this._localPalette.length);
    }
    do
    {
        uint x = pixelIndex % this._imgDesc.width;
        uint y = pixelIndex / this._imgDesc.width;
        if (this._imgDesc.interlaced())
        {
            uint l = (this._height + 7) / 8;
            uint k = 0;
            if (y < l)
            {
                y *= 8;
            }
            else
            {
                k = l;
                l += (this._height + 3) / 8;
                if (y < l)
                {
                    y = 4 + (y - k) * 8;
                }
                else
                {
                    k = l;
                    l += (this._height + 1) / 4;
                    if (y < l)
                    {
                        y = 2 + (y - k) * 4;
                    }
                    else
                    {
                        k = l;
                        assert(y < l + this._height / 2);
                        y = 1 + (y - k) * 2;
                    }
                }
            }
            if (this._subImgPixelFormat == PixelFormat.Format8bppIndexed)
            {
                pixelIndex = cast(uint)(stride * y + x);
            }
        }
        if (this._subImgPixelFormat == PixelFormat.Format1bppIndexed)
        {
            if (colorIndex == 1)
            {
                pixelIndex = cast(uint)(stride * y + x / 8);
                data[pixelIndex] |= 1 << (7 - (x % 8));
            }
        }
        else if (this._subImgPixelFormat == PixelFormat.Format4bppIndexed)
        {
            pixelIndex = cast(uint)(stride * y + x / 2);
            data[pixelIndex] |= colorIndex << ((1 - (x % 2)) * 4);
        }
        else
        {
            assert(this._subImgPixelFormat == PixelFormat.Format8bppIndexed);
            assert(stride == this._imgDesc.width);
            data[pixelIndex] = cast(ubyte) colorIndex;
        }
    }

    /**
     * Tries to read the next frame in the file.
     * The [state] property must be equal to either [LoadState.BeforeInfo] or [LoadState.BeforeImage].
     * The function sets it to a value representing the new state of the loader.
     *
     * Returns:
     *     A [Bitmap] instance if data is read correctly from the file.
     *     In this case the [state] property is set to either [LoadState.BeforeInfo] or [LoadState.End].
     *     A null value if invalid data is encountered.
     *     In this case the [state] property is set to [LoadState.Invalid].
     */
    public Bitmap nextImage()
    in (this.state == LoadState.BeforeImage || this.state == LoadState.BeforeInfo)
    {
        if (this.state == LoadState.BeforeInfo)
        {
            this.nextInfo();
            if (this.state == LoadState.Invalid)
            {
                return this.end(null);
            }
        }
        this._state = LoadState.Invalid;
        ubyte rootSize;
        if (this._fp.rawRead((&rootSize)[0 .. 1]).length != 1)
        {
            return this.end(null);
        }
        if (rootSize < this._localBpp || rootSize < 2 || rootSize >= 12)
        {
            return this.end(null);
        }
        ubyte compressionSize = cast(ubyte)(rootSize + 1);
        size_t cc = 1 << rootSize;
        size_t eoi = cc + 1;
        TableEntry[] table = [];
        uint imgSize = (cast(uint) this._imgDesc.width) * this._imgDesc.height;
        Bitmap img = new Bitmap(this._imgDesc.width, this._imgDesc.height,
                this._subImgPixelFormat, cast(immutable) this._localPalette);
        size_t stride = img.stride;
        ubyte[] data = cast(ubyte[]) img.data;
        if (this._subImgPixelFormat != PixelFormat.Format8bppIndexed)
        {
            data[] = 0;
        }
        uint index = 0;
        int first = true;
        ubyte byteCount;
        ushort code;
        ushort old;
        uint bitIndex = 16;
        ubyte[259] block;
        int maxColorIndex = 0;
        do
        {
            this._fp.rawRead((&byteCount)[0 .. 1]);
            this._fp.rawRead(block[2 .. byteCount + 2]);
            if (first)
            {
                if (byteCount == 0)
                {
                    return this.end(null);
                }
                first = false;
                code = readCode(block, compressionSize, bitIndex);
                bitIndex += compressionSize;
                old = code;
                if (code < this._localPalette.length)
                {
                    assert(index == 0);
                    this.setPixel(data, stride, 0, code);
                    maxColorIndex = max(maxColorIndex, code);
                    index++;
                }
                else if (code != cc)
                {
                    return this.end(null);
                }
            }
            while (code != eoi && bitIndex <= 16 + byteCount * 8 - compressionSize)
            {
                code = readCode(block, compressionSize, bitIndex);
                bitIndex += compressionSize;
                if ((code == eoi) ^ (index == imgSize))
                {
                    return this.end(null);
                }
                if (code >= this._localPalette.length && code < cc)
                {
                    return this.end(null);
                }
                if (code == cc)
                {
                    table.length = 0;
                    compressionSize = cast(ubyte)(rootSize + 1);
                }
                else if (code != eoi)
                {
                    ushort k;
                    if (code <= eoi + table.length)
                    {
                        k = code;
                    }
                    else if (code == eoi + table.length + 1)
                    {
                        k = old;
                    }
                    else
                    {
                        return this.end(null);
                    }
                    uint shift;
                    if (k > eoi)
                    {
                        TableEntry entry = table[k - eoi - 1];
                        if (index + entry.length - 1 >= imgSize)
                        {
                            return this.end(null);
                        }
                        shift = entry.length;
                        while (k > eoi)
                        {
                            assert(entry.k < cc);
                            this.setPixel(data, stride, index + entry.length - 1, entry.k);
                            maxColorIndex = max(maxColorIndex, entry.k);
                            k = entry.prefix;
                            if (k > eoi)
                            {
                                assert(table[k - eoi - 1].length + 1 == entry.length);
                                entry = table[k - eoi - 1];
                            }
                        }
                        assert(entry.prefix < cc);
                        assert(entry.length == 2);
                    }
                    else
                    {
                        shift = 1;
                    }
                    assert(k < cc);
                    this.setPixel(data, stride, index, k);
                    maxColorIndex = max(maxColorIndex, k);
                    if (code == eoi + table.length + 1)
                    {
                        assert(index + shift <= imgSize);
                        if (index + shift == imgSize)
                        {
                            return this.end(null);
                        }
                        assert(k < cc);
                        this.setPixel(data, stride, index + shift, k);
                        maxColorIndex = max(maxColorIndex, k);
                        shift++;
                    }
                    index += shift;
                    assert(k < cc);
                    if (old != cc && (compressionSize < 12 || table.length + eoi + 1 < (1 << 12) - 1))
                    {
                        uint subLength;
                        if (old < cc)
                        {
                            subLength = 1;
                        }
                        else
                        {
                            assert(old - eoi <= table.length);
                            subLength = table[old - eoi - 1].length;
                        }
                        table ~= TableEntry(old, k, subLength + 1);
                        assert(eoi + 1 + table.length <= 1 << compressionSize);
                        if (eoi + 1 + table.length == 1 << compressionSize)
                        {
                            compressionSize++;
                            assert(compressionSize <= 12);
                        }
                    }
                }
                old = code;
            }
            if (byteCount == 1)
            {
                bitIndex -= 8;
            }
            else if (byteCount >= 2)
            {
                block[0 .. 2] = block[byteCount .. byteCount + 2];
                bitIndex -= byteCount * 8;
            }
        }
        while (byteCount != 0);
        if (code != eoi)
        {
            return this.end(null);
        }
        assert(index == imgSize);
        assert(this._wholeImage[this._imageIndex] == (this._imgDesc.left == 0
                && this._imgDesc.width == this._width && this._imgDesc.top == 0
                && this._imgDesc.height == this._height));
        Rectangle rect = Rectangle(this._imgDesc.left, this._imgDesc.top,
                this._imgDesc.width, this._imgDesc.height);
        if (!this._wholeImage[this._imageIndex])
        {
            Bitmap newImg;
            if (this._pixelFormat.indexed)
            {
                newImg = new Bitmap(this._width, this._height,
                        this._pixelFormat, cast(immutable) this._localPalette);
                if (this._imageIndex == 0)
                {
                    assert(this._localPalette == this._globalPalette);
                    newImg.paintIndex(this._background);
                    maxColorIndex = max(maxColorIndex, this._background);
                }
            }
            else
            {
                newImg = new Bitmap(this._width, this._height, this._pixelFormat);
                if (this._imageIndex == 0)
                {
                    newImg.paint(this._backgroundColor);
                }
            }
            assert(this._imageIndex > 0);
            assert(this._prev !is null);
            newImg.copyFrom(this._prev);
            Bitmap slice = newImg.slice(rect);
            if (img.opaque())
            {
                slice.copyFrom(img);
            }
            else
            {
                slice.blendFrom(img);
            }
            img = newImg;
            maxColorIndex = max(maxColorIndex, this._maxPrevColorIndex);
        }
        if (this._imageIndex + 1 < this.length && !this._wholeImage[this._imageIndex + 1])
        {
            final switch (this._control.get.disposalMethod())
            {
            case DisposalMethod.NotSpecified, DisposalMethod.DoNotDispose:
                if (this._imageIndex > 0
                        && this._prev.pixelFormat == this._pixelFormat
                        && this._prev.palette == this._localPalette)
                {
                    this._prev.copyFrom(img);
                }
                else
                {
                    this._prev = img.clone();
                    this._maxPrevColorIndex = maxColorIndex;
                }
                break;
            case DisposalMethod.RestoreBackground:
                if (this._globalPalette == [])
                {
                    return this.end(null);
                }
                if (this._imageIndex == 0)
                {
                    PixelFormat pixelFormat;
                    if (this._globalBpp == 1)
                    {
                        pixelFormat = PixelFormat.Format1bppIndexed;
                    }
                    else if (this._globalBpp <= 4)
                    {
                        pixelFormat = PixelFormat.Format4bppIndexed;
                    }
                    else
                    {
                        pixelFormat = PixelFormat.Format8bppIndexed;
                    }
                    Color[] prevPalette;
                    prevPalette = this._globalPalette;
                    this._prev = new Bitmap(this._width, this._height,
                            pixelFormat, cast(immutable) prevPalette);
                    this._prev.paintIndex(this._background);
                    this._maxPrevColorIndex = this._background;
                }
                else
                {
                    Bitmap slice = this._prev.slice(rect);
                    if (this._prev.indexed)
                    {
                        if (this._prev.palette == this._globalPalette)
                        {
                            slice.paintIndex(this._background);
                        }
                        else
                        {
                            ptrdiff_t colorIndex = countUntil(this._prev.palette,
                                    this._backgroundColor);
                            if (colorIndex == -1)
                            {
                                PixelFormat pixelFormat;
                                if (this._backgroundColor.a == 255 && this._prev.opaque())
                                {
                                    pixelFormat = PixelFormat.Format24bppRgb;
                                }
                                else
                                {
                                    pixelFormat = PixelFormat.Format32bppRgba;
                                }
                                Bitmap newPrev = new Bitmap(this.width, this.height, pixelFormat);
                                newPrev.copyFrom(this._prev);
                                this._prev = newPrev;
                                slice = this._prev.slice(rect);
                                slice.paint(this._backgroundColor);
                            }
                            else
                            {
                                slice.paintIndex(cast(ubyte) colorIndex);
                            }
                        }
                    }
                    else
                    {
                        slice.paint(this._backgroundColor);
                    }
                }
                break;
            case DisposalMethod.RestorePrevious:
                if (this._imageIndex == 0)
                {
                    return this.end(null);
                }
                break;

            }
        }
        this._imageIndex++;
        if (this._imageIndex == this.length)
        {
            this._globalPalette = [];
            this._localPalette = [];
            ubyte terminator;
            int maxChunks = -1;
            this.processExtensionBlocks(terminator, maxChunks);
            assert(terminator == ';');
            this.end();
            this._state = LoadState.End;
        }
        else
        {
            this._state = LoadState.BeforeInfo;
        }
        if (img.indexed)
        {
            img.palette = img.palette[0 .. maxColorIndex + 1];
        }
        return img;
    }

    /**
     * Skips the next frame in the file.
     * The [state] property must be equal to either [LoadState.BeforeInfo] or [LoadState.BeforeImage].
     * The function sets it to a value representing the new state of the loader.
     */
    public void skipImage()
    in (this.state == LoadState.BeforeImage || this.state == LoadState.BeforeInfo)
    {
        if (this.state == LoadState.BeforeInfo)
        {
            this.nextInfo();
            if (this.state == LoadState.Invalid)
            {
                return this.end();
            }
        }
        if (this._imageIndex + 1 < this.length && !this._wholeImage[this._imageIndex + 1])
        {
            this.nextImage();
        }
        else
        {
            ubyte byteCount;
            do
            {
                this._fp.rawRead((&byteCount)[0 .. 1]);
                this._fp.seek(byteCount, SEEK_CUR);
            }
            while (byteCount != 0);
            this._imageIndex++;
        }
    }

    /**
     * Tries to read the whole animation from the file.
     * The function can only be called if the [nextInfo], [nextImage] and [skipImage] functions have never been called on this loader.
     * The [state] property is set by the function to a value representing the new state of the loader.
     *
     * Returns:
     *     An [Animation] instance if data is read correctly from the file.
     *     In this case the [state] property is set to [LoadState.End].
     *     A null value if invalid data is encountered.
     *     In this case the [state] property is set to [LoadState.Invalid].
     */
    public Animation wholeAnimation()
    in (this.state == LoadState.BeforeInfo)
    {
        Bitmap[] frames = new Bitmap[this.length];
        double[] durations = new double[this.length];
        for (int i = 0; i < this.length; i++)
        {
            this.nextInfo();
            if (this.state == LoadState.Invalid)
            {
                return this.end(null);
            }
            durations[i] = this.duration;
            frames[i] = this.nextImage();
            if (this.state == LoadState.Invalid)
            {
                return this.end(null);
            }
        }
        return new Animation(frames, durations, this._netscapeSeen ? this._plays : 1);
    }
}

/**
 * Represents the Graphics Interchange Format.
 */
public final class GifFormat : AnimatedImageFormat
{
    private static GifFormat _instance;

    @nogc @safe private pure this() nothrow
    {
    }

    /**
     * Returns the instance of the singleton class [GifFormat].
     *
     * Returns: The singular instance of this class.
     */
    @safe public static GifFormat instance() nothrow
    {
        if (_instance is null)
        {
            _instance = new GifFormat();
        }
        return _instance;
    }

    /**
     * Checks whether a file is a (possibly animated) file in the Graphics Interchange Format, based on its first bytes.
     * It doesn't distinguish between animated and non-animated files.
     *
     * Params:
     *     head = The beginning of the file.
     *
     * Returns:
     *     `true` if the file is a in the Graphics Interchange Format, `false` otherwise.
     *     If not enough bytes are provided, `false` is returned.
     */
    @nogc @safe public override bool checkFormat(const ubyte[] head) const nothrow
    {
        return head[0 .. 6] == "GIF87a" || head[0 .. 6] == "GIF89a";
    }

    /**
     * Creates a loader for the given file.
     * The loader, upon creation, reads information about the whole file, learning the number of frames it contains, as well as the width and height of the frames.
     *
     * Prams:
     *     fp =
     *         The file pointer to be used.
     *         It must be open for binary read.
     *         It must refer to a file in this format and point to its beginning.
     *         The animation file may be part of a larger file.
     *         Any data preceding to the file pointer is ignored.
     *
     * Returns: The created loader.
     */
    public override GifLoader loader(ref File fp) const
    {
        return new GifLoader(fp);
    }

    private static void condOutputSubBlock(ref File fp, ubyte[] block, ref uint bitIndex)
    {
        if (bitIndex >= 255 << 3)
        {
            fp.rawWrite!ubyte([255]);
            fp.rawWrite(block[0 .. 255]);
            bitIndex -= 255 << 3;
            uint byteIndex = (bitIndex + 7) >> 3;
            block[0 .. byteIndex] = block[255 .. 255 + byteIndex];
            block[byteIndex .. $] = 0;
        }
    }

    private static void writeFrame(ref File fp, Rectangle rect, immutable Color[] palette,
            immutable Color[] globalPalette, ubyte globalBpp, const Bitmap frame)
    {
        fp.rawWrite(",");
        ImageDescriptor imgDesc;
        imgDesc.left = cast(ushort) rect.x;
        imgDesc.top = cast(ushort) rect.y;
        imgDesc.width = cast(ushort) rect.width;
        imgDesc.height = cast(ushort) rect.height;
        imgDesc.packed = 0;
        bool localPalette;
        ubyte localBpp;
        if (palette != globalPalette)
        {
            localPalette = true;
            localBpp = cast(ubyte) rightZeros(next2Power(cast(uint) palette.length));
            imgDesc.localPalette(true);
            imgDesc.bpp(localBpp);
        }
        else
        {
            localPalette = false;
            localBpp = globalBpp;
        }
        assert(imgDesc.valid(GifSpec.GIF89a));
        imgDesc = leConv(imgDesc);
        fp.rawWrite([imgDesc]);
        if (localPalette)
        {
            for (int i = 0; i < palette.length; i++)
            {
                fp.rawWrite!ubyte([palette[i].r, palette[i].g, palette[i].b]);
            }
            for (size_t i = palette.length; i < 1 << localBpp; i++)
            {
                fp.rawWrite!ubyte([0, 0, 0]);
            }
        }
        Bitmap slice;
        if (rect == Rectangle(0, 0, frame.width, frame.height))
        {
            slice = cast(Bitmap) frame;
        }
        else
        {
            slice = cast(Bitmap) frame.slice(rect);
        }
        if (frame.palette != palette)
        {
            Bitmap newImg = new Bitmap(slice.width, slice.height,
                    PixelFormat.Format8bppIndexed, palette);
            newImg.copyFrom(slice);
            slice = newImg;
        }
        TableEntry[] table = [];
        ubyte rootSize;
        if (palette.length == 2)
        {
            rootSize = 2;
        }
        else
        {
            rootSize = localBpp;
        }
        fp.rawWrite!ubyte([rootSize]);
        ubyte compressionSize = cast(ubyte)(rootSize + 1);
        ushort cc = cast(ushort)(1 << rootSize);
        ushort eoi = cast(ushort)(cc + 1);
        ubyte[259] block;
        block[] = 0;
        uint bitIndex = 0;
        ushort currPrefix;
        uint currLength = 0;
        writeCode(block, cc, bitIndex);
        assert(readCode(block, compressionSize, bitIndex) == cc);
        bitIndex += compressionSize;
        foreach (int y; slice.yTopDown)
        {
            foreach (int x, ubyte k; slice.scanLineIndices(y))
            {
                if (currLength == 0)
                {
                    currPrefix = k;
                    currLength = 1;
                }
                else
                {
                    ptrdiff_t index = countUntil!(e => e.prefix == currPrefix && e.k == k)(table);
                    if (index == -1)
                    {
                        table ~= TableEntry(currPrefix, k, currLength + 1);
                        writeCode(block, currPrefix, bitIndex);
                        assert(readCode(block, compressionSize, bitIndex) == currPrefix);
                        bitIndex += compressionSize;
                        condOutputSubBlock(fp, block, bitIndex);
                        if (eoi + table.length == 1 << compressionSize)
                        {
                            if (compressionSize < 12)
                            {
                                compressionSize++;
                            }
                            else
                            {
                                writeCode(block, cc, bitIndex);
                                assert(readCode(block, compressionSize, bitIndex) == cc);
                                bitIndex += compressionSize;
                                condOutputSubBlock(fp, block, bitIndex);
                                compressionSize = cast(ubyte)(rootSize + 1);
                                table.length = 0;
                            }
                        }
                        currPrefix = k;
                        currLength = 1;
                    }
                    else
                    {
                        assert(table[index].length == currLength + 1);
                        currPrefix = cast(ushort)(index + eoi + 1);
                        currLength++;
                    }
                }
            }
        }
        writeCode(block, currPrefix, bitIndex);
        assert(readCode(block, compressionSize, bitIndex) == currPrefix);
        bitIndex += compressionSize;
        condOutputSubBlock(fp, block, bitIndex);
        writeCode(block, eoi, bitIndex);
        assert(readCode(block, compressionSize, bitIndex) == eoi);
        bitIndex += compressionSize;
        condOutputSubBlock(fp, block, bitIndex);
        if (bitIndex > 0)
        {
            ubyte byteCount = cast(ubyte)((bitIndex + 7) >> 3);
            fp.rawWrite!ubyte([byteCount]);
            fp.rawWrite(block[0 .. byteCount]);
        }
        fp.rawWrite!ubyte([0]);
    }

    /**
     * Exports the given animation to the given file.
     * After the operation, the given file pointer is set to the end of the written data (also the end of the file).
     *
     * Params:
     *     fp =
     *         The file pointer to be used.
     *         It must be open for binary write.
     *         Any data preceding the file pointer is left untouched.
     *     anim =
     *         The animation to be exported.
     *         It cannot be null.
     *
     * Throws: If the animation is not valid, it contains pixels with alpha values other than 0 and 255, its width or height exceed `ushort.max` or the duration of a frame exceeds the maximum allowed.
     */
    public override void save(ref File fp, const Animation anim) const
    in (anim !is null)
    {
        enforce(anim.valid());
        fp.rawWrite("GIF89a");
        ScreenDescriptor scrDesc;
        enforce(anim.width <= ushort.max && anim.height <= ushort.max);
        scrDesc.width = cast(ushort) anim.width;
        scrDesc.height = cast(ushort) anim.height;
        scrDesc.pixelRatio = 0;
        scrDesc.packed = 0;
        immutable(Color)[] globalPalette = [];
        bool transparentBackground = false;
        bool[] opaque = new bool[anim.length];
        foreach (size_t i, const Bitmap frame; anim.frames)
        {
            opaque[i] = frame.opaque();
            if (!opaque[i])
            {
                enforce(frame.checkAll(c => c.a == 0 || c.a == 255));
                if (i > 0)
                {
                    transparentBackground = true;
                }
            }
            if (frame.palette.length > globalPalette.length
                    && frame.palette[0 .. globalPalette.length] == globalPalette)
            {
                globalPalette = frame.palette;
            }
        }
        ptrdiff_t globalTransparentIndex = countUntil!(c => c.a == 0)(globalPalette);
        const Bitmap firstFrame = anim.frames[0];
        if (transparentBackground)
        {
            if (!firstFrame.indexed || globalTransparentIndex == -1)
            {
                if (!opaque[0])
                {
                    globalPalette = cast(immutable) firstFrame.palettize(256);
                    globalTransparentIndex = countUntil!(c => c.a == 0)(globalPalette);
                }
                if (globalTransparentIndex == -1)
                {
                    globalPalette = cast(immutable) firstFrame.palettize(255);
                    globalPalette ~= Color(0, 0, 0, 0);
                    globalTransparentIndex = 255;
                }
            }
            scrDesc.background = cast(ubyte) globalTransparentIndex;
        }
        else
        {
            scrDesc.background = 0;
        }
        if (globalTransparentIndex >= 0)
        {
            globalPalette = filterPalette(globalPalette, globalTransparentIndex);
        }
        ubyte globalBpp;
        if (globalPalette != [])
        {
            scrDesc.globalPalette(true);
            globalBpp = cast(ubyte) rightZeros(next2Power(cast(uint) globalPalette.length));
            scrDesc.colRes(globalBpp);
            scrDesc.bpp(globalBpp);
        }
        assert(scrDesc.valid(GifSpec.GIF89a));
        scrDesc = leConv(scrDesc);
        fp.rawWrite([scrDesc]);
        if (globalPalette != [])
        {
            for (int i = 0; i < globalPalette.length; i++)
            {
                fp.rawWrite!ubyte([
                    globalPalette[i].r, globalPalette[i].g, globalPalette[i].b
                ]);
            }
            for (size_t i = globalPalette.length; i < 1 << globalBpp; i++)
            {
                fp.rawWrite!ubyte([0, 0, 0]);
            }
        }
        fp.rawWrite!ubyte(['!', 0xFF, 11]);
        fp.rawWrite("NETSCAPE2.0");
        fp.rawWrite!ubyte([3, 1]);
        fp.rawWrite([leConv(cast(ushort) anim.plays)]);
        fp.rawWrite!ubyte([0]);
        Rectangle[] rects = new Rectangle[anim.length];
        immutable(Color)[][] palettes = new immutable(Color)[][anim.length];
        Bitmap prevImg;
        bool prevExact = false;
        foreach (size_t i, const Bitmap frame; anim.frames)
        {
            bool exact = true;
            if (transparentBackground && i == 0)
            {
                palettes[i] = globalPalette;
                exact = frame.indexed && any!(c => c.a == 0)(frame.palette);
            }
            else if (frame.indexed)
            {
                if (globalPalette.length >= frame.palette.length
                        && frame.palette == globalPalette[0 .. frame.palette.length])
                {
                    palettes[i] = globalPalette;
                }
                else
                {
                    ptrdiff_t frameTransparentIndex = countUntil!(c => c.a == 0)(frame.palette);
                    if (frameTransparentIndex >= 0)
                    {
                        palettes[i] = filterPalette(frame.palette, frameTransparentIndex);
                    }
                    else
                    {
                        palettes[i] = frame.palette;
                    }
                }
            }
            else
            {
                palettes[i] = cast(immutable) frame.palettize(256, exact);
            }
            if (!(prevExact && exact))
            {
                rects[i] = Rectangle(0, 0, anim.width, anim.height);
            }
            else if (opaque[i])
            {
                int xMin = int.max;
                int yMin = int.max;
                int xMax = -1;
                int yMax = -1;
                for (int y = 0; y < frame.height; y++)
                {
                    auto r1 = prevImg.scanLine(prevImg.yTopDown[y]);
                    auto r2 = frame.scanLine(frame.yTopDown[y]);
                    for (int x = 0; x < frame.width; x++)
                    {
                        if (r1[x] != r2[x])
                        {
                            xMin = min(x, xMin);
                            xMax = max(x, xMax);
                            yMin = min(y, yMin);
                            yMax = max(y, yMax);
                        }
                    }
                }
                Rectangle rect;
                if (xMax == -1)
                {
                    rect = Rectangle(0, 0, 1, 1);
                }
                else
                {
                    rect = Rectangle(xMin, yMin, xMax - xMin + 1, yMax - yMin + 1);
                }
                rects[i] = rect;
            }
            else
            {
                int xMin = int.max;
                int yMin = int.max;
                int xMax = -1;
                int yMax = -1;
                for (int y = 0; y < frame.height; y++)
                {
                    auto r = frame.scanLine(frame.yTopDown[y]);
                    for (int x = 0; x < frame.width; x++)
                    {
                        if (r[x].a == 255)
                        {
                            xMin = min(x, xMin);
                            xMax = max(x, xMax);
                            yMin = min(y, yMin);
                            yMax = max(y, yMax);
                        }
                    }
                }
                Rectangle rect;
                if (xMax == -1)
                {
                    rect = Rectangle(0, 0, 1, 1);
                }
                else
                {
                    rect = Rectangle(xMin, yMin, xMax - xMin + 1, yMax - yMin + 1);
                }
                rects[i] = rect;
            }
            prevImg = cast(Bitmap) frame;
            prevExact = exact;
        }
        foreach (size_t i, const Bitmap frame; anim.frames)
        {
            fp.rawWrite!ubyte(['!', 0xF9, 4]);
            ptrdiff_t frameTransparentIndex = countUntil!(c => c.a == 0)(palettes[i]);
            GraphicControl control;
            real duration = round(anim.durations[i] * 100);
            enforce(duration < ushort.max);
            control.delayTime = cast(ushort) duration;
            control.packed = 0;
            if (frameTransparentIndex >= 0)
            {
                control.transparency(true);
                control.transparent = cast(ubyte) frameTransparentIndex;
            }
            if (i + 1 == anim.length)
            {
                control.disposalMethod(DisposalMethod.NotSpecified);
            }
            else if (!opaque[i + 1])
            {
                assert(transparentBackground);
                control.disposalMethod(DisposalMethod.RestoreBackground);
            }
            else if (rects[i + 1] == Rectangle(0, 0, anim.width, anim.height))
            {
                control.disposalMethod(DisposalMethod.NotSpecified);
            }
            else
            {
                control.disposalMethod(DisposalMethod.DoNotDispose);
            }
            control = leConv(control);
            fp.rawWrite([control]);
            fp.rawWrite!ubyte([0]);
            writeFrame(fp, rects[i], palettes[i], globalPalette, globalBpp, frame);
        }
        fp.rawWrite(";");
    }

    /**
     * Exports the given image to the given Graphics Interchange Format file.
     * After the operation, the given file pointer is set to the end of the written data (also the end of the file).
     *
     * Params:
     *     fp =
     *         The file pointer to be used.
     *         It must be open for binary write.
     *         Any data preceding the file pointer is left untouched.
     *     bmp =
     *         The image to be exported.
     *         It cannot be null.
     *
     * Throws: If the given image is not valid, it contains pixels with alpha values other than 0 and 255 or its width or height exceed `ushort.max`.
     */
    public void save(ref File fp, const Bitmap bmp) const
    in (bmp !is null)
    {
        enforce(bmp.valid());
        enforce(bmp.checkAll(c => c.a == 0 || c.a == 255));
        immutable(Color)[] palette = cast(immutable) bmp.palettize(256);
        ptrdiff_t transparentIndex = countUntil!(c => c.a == 0)(palette);
        if (transparentIndex >= 0)
        {
            fp.rawWrite("GIF89a");
        }
        else
        {
            fp.rawWrite("GIF87a");
        }
        ScreenDescriptor scrDesc;
        enforce(bmp.width <= ushort.max && bmp.height <= ushort.max);
        scrDesc.width = cast(ushort) bmp.width;
        scrDesc.height = cast(ushort) bmp.height;
        scrDesc.pixelRatio = 0;
        scrDesc.packed = 0;
        scrDesc.background = 0;
        scrDesc.globalPalette(true);
        ubyte bpp = cast(ubyte) rightZeros(next2Power(cast(uint) palette.length));
        scrDesc.colRes(bpp);
        scrDesc.bpp(bpp);
        assert(scrDesc.valid(GifSpec.GIF89a));
        scrDesc = leConv(scrDesc);
        fp.rawWrite([scrDesc]);
        for (int i = 0; i < palette.length; i++)
        {
            fp.rawWrite!ubyte([palette[i].r, palette[i].g, palette[i].b]);
        }
        for (size_t i = palette.length; i < 1 << bpp; i++)
        {
            fp.rawWrite!ubyte([0, 0, 0]);
        }
        fp.rawWrite!ubyte(['!', 0xF9, 4]);
        GraphicControl control;
        control.delayTime = 0;
        control.packed = 0;
        if (transparentIndex >= 0)
        {
            control.transparency(true);
            control.transparent = cast(ubyte) transparentIndex;
        }
        control.disposalMethod(DisposalMethod.NotSpecified);
        control = leConv(control);
        fp.rawWrite([control]);
        fp.rawWrite!ubyte([0]);
        writeFrame(fp, Rectangle(0, 0, bmp.width, bmp.height), palette, palette, bpp, bmp);
        fp.rawWrite(";");
    }
}
