// Browser material builder. Runs in a separate worker on one ORIGINAL RGBA
// sheet at a time. Neither learned paint, lighting nor screen pixels enter
// the reflectance solve. See tools/reflectance.py and tools/relief.py.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstring>
#include <numeric>
#include <vector>
#ifdef __EMSCRIPTEN__
#include <emscripten/emscripten.h>
#define EXPORT EMSCRIPTEN_KEEPALIVE
#else
#define EXPORT
#endif

namespace {
using Field=std::vector<float>;
using Pixel=unsigned char;
constexpr float pi=3.14159265359f;
float unit(float t) {return std::clamp(t,0.f,1.f);}
float smooth(float t) {t=unit(t);return t*t*(3-2*t);}
float sq(float t) {return t*t;}
Pixel byte(float t) {return Pixel(std::clamp(t+.5f,0.f,255.f));}
struct Grid {
    int w,h,n;bool tile;
    Grid(int w,int h,bool tile):w(w),h(h),n(w*h),tile(tile) {}
    int coord(int x,int size) const {return tile?x&(size-1):std::clamp(x,0,size-1);}
    int at(int x,int y) const {return coord(y,h)*w+coord(x,w);}
    int step(int i,int axis,int d) const {return axis?at(i%w,i/w+d):at(i%w+d,i/w);}
    Field box(Field a,int r) const {
        Field tmp(n);
        for (int axis=0;axis<2;axis++) {
            int m=axis?h:w,s=axis?w:1;
            for (int j=0;j<n/m;j++) {
                int p=axis?j:j*w;
                double sum=0;
                for (int i=-r;i<=r;i++) sum+=a[p+s*coord(i,m)];
                for (int i=0;i<m;i++) {
                    tmp[p+s*i]=float(sum/(2*r+1));
                    sum+=double(a[p+s*coord(i+r+1,m)])-a[p+s*coord(i-r,m)];
                }
            }
            a.swap(tmp);
        }
        return a;
    }
};
// Screened Poisson solve in the same Fourier basis as the offline tool.
// Periodic boundaries on world tiles, even extension for model UV sheets.
using Complex=std::complex<float>;
void transform(std::vector<Complex> &z,int w,int h,bool inverse) {
    for (int axis=0;axis<2;axis++) {
        int m=axis?h:w,s=axis?w:1;
        std::vector<Complex> root(m/2);
        for (int k=0;k<m/2;k++) root[k]=std::polar(1.f,(inverse?2:-2)*pi*k/m);
        for (int line=0;line<w*h/m;line++) {
            auto a=z.data()+(axis?line:line*w);
            for (int i=1,j=0;i<m;i++) {
                int bit=m>>1;
                while (j&bit) {j^=bit;bit>>=1;}
                j^=bit;
                if (i<j) std::swap(a[s*i],a[s*j]);
            }
            for (int half=1;half<m;half*=2) {
                int skip=m/(half*2);
                for (int k=0;k<m;k+=half*2) for (int j=0;j<half;j++) {
                    int i=(k+j)*s;
                    auto a0=a[i],a1=a[i+half*s]*root[j*skip];
                    a[i]=a0+a1;a[i+half*s]=a0-a1;
                }
            }
        }
    }
}
Field illumination(const Grid &g,const Field &logY,const Pixel *src) {
    const int r=std::max(1,std::min(g.w,g.h)/48);
    const float span=2*r+1;
    Field low=g.box(g.box(logY,r),r),chroma[3],div(g.n);
    for (int c=0;c<3;c++) {
        Field v(g.n);for (int i=0;i<g.n;i++) v[i]=src[4*i+c]/255.f;
        chroma[c]=g.box(g.box(std::move(v),r),r);
    }
    for (int i=0;i<g.n;i++) {
        float sum=.06f+chroma[0][i]+chroma[1][i]+chroma[2][i];
        for (auto &c:chroma) c[i]=(c[i]+.02f)/sum;
    }
    for (int axis=0;axis<2;axis++) for (int i=0;i<g.n;i++) {
        int j=g.step(i,axis,1);
        float d=low[j]-low[i],hue=0;
        for (auto &c:chroma) hue+=sq(c[j]-c[i]);
        float flux=d/(1+sq(sq(d*span/.22f))+hue*sq(span/.038f));
        div[i]-=flux;div[j]+=flux;
    }
    int w=g.tile?g.w:2*g.w,h=g.tile?g.h:2*g.h;
    std::vector<Complex> field(w*h);
    for (int y=0;y<h;y++) for (int x=0;x<w;x++)
        field[y*w+x]=div[(y<g.h?y:h-1-y)*g.w+(x<g.w?x:w-1-x)];
    transform(field,w,h,false);
    Field col(w);float screen=sq(3.f/std::max(g.w,g.h));
    for (int x=0;x<w;x++) col[x]=4*sq(sinf(pi*x/w))+screen;
    for (int y=0;y<h;y++) {
        float row=4*sq(sinf(pi*y/h));
        for (int x=0;x<w;x++) field[y*w+x]/=float(w*h)*(col[x]+row);
    }
    field[0]=0;transform(field,w,h,true);
    for (int y=0;y<g.h;y++) for (int x=0;x<g.w;x++) div[y*g.w+x]=field[y*w+x].real();
    return div;
}
struct Profile { float rough,metal,relief,light,glint; };
void zones(int sheet,float u,float v,float y,Profile &p) {
    auto oval=[&](float x,float z,float rx,float rz){return smooth(3*(1-sq((u-x)/rx)-sq((v-z)/rz)));};
    if (sheet==1 || sheet==2) {
        float eye=oval(.989f,.378f,.079f,.047f)+(sheet==1?oval(.652f,.379f,.093f,.045f):0);
        p.rough-=.23f*eye*smooth((y-.06f)/.22f);
    } else if (sheet==3) {
        float lower=smooth((v-.49f)/.05f),boot=lower*smooth((.51f-u)/.04f);
        float buckle=boot*smooth((u-.24f)/.04f)*smooth((v-.63f)/.05f)*smooth((.89f-v)/.04f)*smooth((y-.22f)/.17f);
        float neck=oval(.17f,.01f,.13f,.077f);
        p.rough-=.32f*boot+.13f*buckle+.23f*neck;p.metal+=.62f*buckle;
        p.relief*=1-neck;p.light*=(1-neck)*(1-lower);
    } else if (sheet==4) {
        float apron=smooth((u-.565f)/.035f)*smooth((.92f-u)/.035f)*smooth((.61f-v)/.045f);
        p.rough-=.065f*apron;p.light*=1-apron;
    } else if (sheet==5 || sheet==6) {
        float cuff=smooth((.167f-v)/.025f)*smooth((.77f-u)/.025f);
        p.rough+=.23f*cuff;p.relief+=.04f*cuff;
    } else if (sheet==7) {
        float horn=smooth((u-.40f)/.20f)*smooth((v-.42f)/.10f);
        p.rough+=.13f*horn;p.relief+=.06f*horn;
    }
}
void reflectance(const Grid &g,const Pixel *src,Pixel *out,Profile p,int kind,int sheet) {
    int n=g.n;Field y(n),logY(n),sat(n),warm(n),grain(n),height(n),peak(n);
    for (int i=0;i<n;i++) {
        auto a=src+4*i;float r=a[0]/255.f,b=a[2]/255.f,k=a[1]/255.f;
        y[i]=.299f*r+.587f*k+.114f*b;logY[i]=logf(.045f+y[i]);peak[i]=std::max({r,k,b});
        sat[i]=(peak[i]-std::min({r,k,b}))/(.12f+y[i]);warm[i]=(r-b)/(.1f+y[i]);
    }
    auto fine=g.box(logY,1),mid=g.box(fine,3);
    for (int i=0;i<n;i++) {grain[i]=fabsf(logY[i]-fine[i]);height[i]=.35f*logY[i]+.65f*fine[i]-mid[i];}
    grain=g.box(std::move(grain),1);if (kind==1) warm=g.box(std::move(warm),1);
    Field narrow,broad,field,mask(n);
    if (p.glint) {narrow=g.box(sat,1);broad=g.box(sat,4);}
    if (p.light) field=illumination(g,logY,src);
    double sum=0,weight=0;
    for (int i=0;i<n;i++) {
        float dark=smooth((y[i]-.025f)/.115f);
        float sheen=p.glint?smooth((fine[i]-mid[i]-.028f)/.27f)*smooth(.5f+(broad[i]-narrow[i])*4)*smooth((y[i]-.16f)/.27f):0;
        auto m=p;
        if (kind==1) {
            float oxide=smooth((warm[i]-.035f)/.37f+.65f*grain[i]);
            m.metal*=1-.86f*oxide;m.rough+=.21f*oxide;
        }
        if (kind!=2) m.rough+=.085f*smooth(grain[i]/.18f)-.15f*p.glint*sheen;
        if (sheet) zones(sheet,(i%g.w+.5f)/g.w,(i/g.w+.5f)/g.h,y[i],m);
        if (p.light) {
            mask[i]=m.light*dark*smooth((1-peak[i])/.14f);field[i]+=p.glint*.32f*sheen/p.light;
            sum+=mask[i]*y[i]*field[i];weight+=mask[i]*y[i];
        }
        auto edge=[&](int a,int b){return (height[b]-height[a])/(1+12*sq(sat[b]-sat[a]));};
        for (int k=0;k<2;k++) {
            float grad=edge(i,g.step(i,k,1))+edge(g.step(i,k,-1),i);
            out[4*i+k]=byte(128-63.75f*m.relief*tanhf(2.6f*grad)*(.4f+.6f*dark));
        }
        out[4*i+2]=byte(255*std::clamp(m.rough,.33f,.95f));out[4*i+3]=byte(255*m.metal);
    }
    float center=float(sum/std::max(1e-6,weight));
    for (int i=0;i<n;i++) out[4*n+i]=p.light?byte(128-127*tanhf(mask[i]*(field[i]-center)/.15f)):128;
}

// RL1-compatible periodic height fields. Build at up to 2x source size; the
// ray step and the slope conversion both use the actual short edge. Use
// structural bands, not the high frequencies invented by neural upscaling.
struct Tile : Grid {
    float scale;
    Tile(int w,int h):Grid(w,h,true),scale(std::max(.25f,std::min(w,h)/1024.f)) {}
    Field blur(Field a,float sigma) const {
        if (sigma>2.5f) {
            // Three boxes matched to the variance of the broader Gaussian.
            int r=int((sqrtf(1+4*sq(sigma))-1)*.5f);
            int high=int(roundf((3*sq(sigma)-r*(r+1))*1.5f/(r+1)));
            for (int j=0;j<3;j++) a=box(std::move(a),r+(j<high));
            return a;
        }
        int r=int(ceilf(sigma*3));Field weights(2*r+1),tmp(n);
        for (int i=-r;i<=r;i++) weights[i+r]=expf(-.5f*sq(i/sigma));
        float inv=1/std::accumulate(weights.begin(),weights.end(),0.f);
        for (int axis=0;axis<2;axis++) {
            for (int y=0;y<h;y++) for (int x=0;x<w;x++) {
                float total=0;
                for (int i=-r;i<=r;i++) total+=weights[i+r]*a[axis?at(x,y+i):at(x+i,y)];
                tmp[y*w+x]=total*inv;
            }
            a.swap(tmp);
        }
        return a;
    }
    Field extreme(const Field &a,int r,bool grow) const {
        Field out=a;
        for (int y=-r;y<=r;y++) {
            int dx=int(roundf(sqrtf(float(r*r-y*y))));
            for (int x=-dx;x<=dx;x++) for (int v=0;v<h;v++) {
                int p=at(0,v+y);
                for (int u=0;u<w;u++) {
                    auto &d=out[v*w+u];float q=a[p+((u+x)&(w-1))];
                    d=grow?std::max(d,q):std::min(d,q);
                }
            }
        }
        return out;
    }
    // Two pairs of chamfer sweeps propagate across the wrapped seam too.
    Field distance(const Field &mask) const {
        Field d(n);for (int i=0;i<n;i++) d[i]=mask[i]?66*scale:0;
        for (int pass=0;pass<4;pass++) {
            int dir=pass&1?1:-1;
            for (int k=0;k<n;k++) {
                int i=dir<0?k:n-1-k,x=i%w,y=i/w;
                d[i]=std::min({d[i],1+d[at(x+dir,y)],1+d[at(x,y+dir)],
                    1.4f+d[at(x+1,y+dir)],1.4f+d[at(x-1,y+dir)]});
                for (int j:{-1,1}) d[i]=std::min(d[i],2.1969f+std::min(d[at(x+j,y+dir*2)],d[at(x+2*j,y+dir)]));
            }
        }
        return d;
    }
    Field masonry(const Field &lum,int kind,bool special) const {
        auto soft=blur(lum,std::max(.65f,1.35f*scale)),wide=blur(lum,10*scale);
        Field far=kind==4?blur(lum,18*scale):Field{},m(n);
        auto quantile=[](Field a,float q) {
            auto k=a.begin()+int((a.size()-1)*q);std::nth_element(a.begin(),k,a.end());return *k;
        };
        float dark=quantile(soft,.06f),median=quantile(lum,.5f);
        for (int i=0;i<n;i++) {
            float s=soft[i],b=wide[i],t=std::clamp(.10f*b,7.f,23.f);
            bool cut=kind==1?s<49:special?s<53:kind==4?(s-b>t || (s-b>.28f*t && s-far[i]>1.15f*t)):
                     kind==3?b-s>std::clamp(.075f*b,8.f,15.f):b-s>std::max(.21f*b,6.f) || s<dark;
            m[i]=!cut;
        }
        int r=int(roundf(scale*(kind==1?3:1))),k=int(roundf(scale*4));
        if (r) m=extreme(extreme(m,r,true),r,false);
        if (k) m=extreme(extreme(m,k,false),k,true);
        auto d=distance(m),lip=blur(d,2*scale),crown=blur(d,6*scale);
        float radius=(kind==1?24:kind==2?17:kind==3?13:16)*scale;
        for (float &v:lip) {float t=unit(v/radius);v=sqrtf(t*(2-t));}
        auto profile=blur(std::move(lip),2*scale),grain=blur(lum,1.6f*scale),level=blur(lum,13*scale);
        for (int i=0;i<n;i++) m[i]=.04f+profile[i]*(.66f+std::clamp((level[i]-median)*.0018f,-.105f,.105f)+
            .0022f*std::clamp(grain[i]-wide[i],-32.f,32.f))+.2f*crown[i]/(66*scale);
        return m;
    }
    Field sculpt(const Field &lum,Field aux,int kind,int repeats) const {
        if (kind<=4) return masonry(lum,kind,repeats<0);
        auto mid=blur(lum,6*scale),wide=blur(lum,(kind<=10?22:21)*scale);
        auto soft=blur(lum,kind<=10?std::max(.58f,1.4f*scale):std::max(.6f,1.65f*scale));
        Field grain(n),broad(n),z(n);
        for (int i=0;i<n;i++) {grain[i]=soft[i]-mid[i];broad[i]=mid[i]-wide[i];}
        if (kind<=10) {
            auto deviation=[&](const Field &f){return sqrtf(std::inner_product(f.begin(),f.end(),f.begin(),0.)/n);};
            float contrast=std::max(6.f,deviation(grain)+deviation(broad));
            for (int i=0;i<n;i++) {
                float a=broad[i],b=grain[i],field;
                switch (kind) {
                    case 5: field=.28f*std::min(a,0.f)+.21f*b+.08f*a;break;
                    case 6: field=.34f*a+.21f*b;break;
                    case 7: field=.26f*a+.22f*b;break;
                    case 8: field=.18f*b+.14f*contrast*sinf(pi*(i%w)/4)*cosf(pi*(i/w)/4);break;
                    case 9: field=.19f*a+.32f*b;break;
                    default:field=.36f*a+.16f*b;
                }
                z[i]=.59f+.43f*tanhf(field/(contrast*.65f));
            }
            return z;
        }
        for (int i=0;i<n;i++) {grain[i]=tanhf(grain[i]/14);broad[i]=tanhf(broad[i]/19);}
        if (kind==11 || (kind==12 && repeats>0)) {
            auto joint=[](int x,int w,int count){float u=(x+.5f)*count/w;u-=floorf(u);return std::min(u,1-u);};
            if (kind==11) {repeats=4;mid=blur(aux,2*scale);wide=blur(aux,13*scale);}
            for (int i=0;i<n;i++) {
                float x=joint(i%w,w,repeats),y=joint(i/w,h,repeats),d=std::min(x,y);
                float t=unit(d/std::min(.18f,.013f*repeats+.014f));
                if (kind==11) z[i]=.39f+.55f*sqrtf(sinf(pi*x)*sinf(pi*y))-.12f*expf(-sq(d/.04f))-
                    .20f*expf(-(x*x+y*y)/.009f)+.17f*(mid[i]-wide[i]);
                else z[i]=.11f+.67f*sqrtf(t*(2-t))+.025f*grain[i];
            }
            return blur(z,kind==11?2*scale:std::max(.55f,1.3f*scale));
        }
        auto grooves=[&](int size) {
            int r=std::max(1,int(roundf(scale*size)));
            auto cut=extreme(extreme(soft,r,true),r,false);
            for (int i=0;i<n;i++) cut[i]-=soft[i];
            return cut;
        };
        auto cut=grooves(kind==13?8:kind==14?12:kind==15?16:kind==17?9:10);
        if (kind==12) {
            for (int i=0;i<n;i++) z[i]=.72f-.55f*unit(cut[i]/26)+.05f*broad[i]+.035f*grain[i];
            return z;
        }
        if (kind==13) {
            for (int i=0;i<n;i++) {cut[i]=std::max(cut[i],.67f*(soft[i]-mid[i]));aux[i]=cut[i]<13;}
            auto dist=distance(aux);
            for (int i=0;i<n;i++) z[i]=.67f+.14f*unit(dist[i]/(17*scale))+.07f*broad[i]-.38f*unit((cut[i]-6)/21);
            return blur(z,std::max(.72f,2.8f*scale));
        }
        if (kind==14) {
            float dx=0,dy=0;
            for (int i=0;i<n;i++) {dx+=fabsf(mid[i]-mid[step(i,0,1)]);dy+=fabsf(mid[i]-mid[step(i,1,1)]);cut[i]=unit(cut[i]/14);}
            int r=int(22*scale);
            for (int i=0;i<n;i++) {
                float split=0;for (int k=-r;k<=r;k++) split+=cut[step(i,dx>dy,k)];
                z[i]=.71f+.1f*broad[i]+.07f*grain[i]-.37f*split/(2*r+1)-.23f*cut[i];
            }
            return blur(z,std::max(.5f,1.4f*scale));
        }
        if (kind==15) {
            auto pores=grooves(4),cortex=blur(lum,11*scale);
            for (int i=0;i<n;i++) z[i]=.68f+.155f*tanhf((cortex[i]-wide[i])/13)-.16f*unit((pores[i]-2)/19)-.26f*unit((cut[i]-7)/26)+.023f*grain[i];
            return blur(z,std::max(.58f,1.7f*scale));
        }
        if (kind==16) {
            for (auto &v:cut) v=unit((v-2)/21);
            auto halo=blur(extreme(cut,int(roundf(5*scale)),true),std::max(.6f,2*scale));
            for (int i=0;i<n;i++) z[i]=.60f+.135f*broad[i]+.16f*(halo[i]-cut[i])-.36f*cut[i]+.04f*grain[i];
            return blur(z,std::max(.64f,1.6f*scale));
        }
        auto clump=blur(aux,9*scale);
        for (int i=0;i<n;i++) z[i]=.37f+.35f*clump[i]+.11f*aux[i]+.13f*broad[i]+.10f*grain[i]-.13f*unit(cut[i]/18);
        return blur(z,2*scale);
    }
    void generate(const Grid &g,const Pixel *src,Pixel *out,int kind,int repeats,int depth) const {
        Field lum(n),aux(n);
        for (int y=0;y<h;y++) for (int x=0;x<w;x++) {
            int i=y*w+x;
            float u=(x+.5f)*g.w/w-.5f,v=(y+.5f)*g.h/h-.5f;
            int a=int(floorf(u)),b=int(floorf(v));u-=a;v-=b;
            for (int j=0;j<2;j++) for (int k=0;k<2;k++) {
                auto p=src+4*g.at(a+j,b+k);float f=(j?u:1-u)*(k?v:1-v);
                lum[i]+=f*(p[0]+p[1]+p[2])/3;
                if (kind==11) aux[i]+=f*p[3]/255;
                if (kind==17) aux[i]+=f*unit((p[1]-.5f*(p[0]+p[2])+1)/14);
            }
        }
        auto z=sculpt(lum,std::move(aux),kind,repeats);
        for (auto &v:z) v=unit(v);
        float slope=24.f*std::min(w,h)*(depth&65535)/65536;
        for (int i=0;i<n;i++) {
            for (int k=0;k<2;k++) out[4*i+k]=std::max<Pixel>(1,byte(128+slope*(z[step(i,k,1)]-z[step(i,k,-1)])));
            out[4*i+2]=byte(z[i]*255);
        }
        // Conservative bound for a five-texel empty-space skip, including
        // the bilinear footprint. Opposite edges are neighbours here too.
        for (int i=0;i<n;i++) {
            Pixel m=0;for (int d=-6;d<=6;d++) m=std::max(m,out[4*step(i,0,d)+2]);
            out[4*i+3]=m;
        }
        for (int i=0;i<n;i++) {
            Pixel m=0;for (int d=-6;d<=6;d++) m=std::max(m,out[4*step(i,1,d)+3]);
            lum[i]=m;
        }
        for (int i=0;i<n;i++) out[4*i+3]=Pixel(lum[i]);
    }
};
}

extern "C" EXPORT int BuildMaterial(const Pixel *src,Pixel *out,int w,int h,int tile,int kind,int sheet,
                                    float rough,float metal,float slope,float light,float glint,
                                    int recipe,int repeats,int depth,int factor) {
    if (!src || !out || w<1 || h<1 || w>512 || h>512 || (w&(w-1)) || (h&(h-1)) ||
        (factor!=1 && factor!=2) || std::max(w,h)*factor>512 || (recipe && !tile)) return 0;
    Grid g(w,h,tile!=0);
    reflectance(g,src,out,{rough,metal,slope,light,glint},kind,sheet);
    if (recipe) Tile(w*factor,h*factor).generate(g,src,out+5*g.n,recipe,repeats,depth);
    return 1;
}
