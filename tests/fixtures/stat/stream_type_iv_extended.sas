/* Reproduce the GLM ModelANOVA and E4 checks on SAS OnDemand 9.4 M9.
   Use WORK only. CLASS levels and the order of effects matter. */
%put BVER=&sysvlong4;
%macro bench(id,omit,model,clas=a b c,na=3,nb=3,nc=2);
data work.osb&id;
  do a=1 to &na; do b=1 to &nb; do c=1 to &nc;
    if not (&omit) then do r=1 to 2+mod(a+b+c,3);
      y=3*a+2*b+c+a*b*c+mod(7*a+11*b+3*c+r,5);
      x=r-2; z=x*x; output;
    end;
  end; end; end;
run;
proc glm data=work.osb&id plots=none;
  class &clas;
  model y=&model / ss2 ss3 ss4 e4;
  ods output ModelANOVA=work.osm&id;
run; quit;
data _null_; set work.osm&id;
  put "BX&id " source HypothesisType df ss best18.;
run;
%mend;
%let full=a b c a*b a*c b*c a*b*c;
%bench(10,(a=1 and b=3) or (a=3 and b ne 3),a b a*b,clas=a b,nc=1);
%bench(11,(a=1 and b ne 1) or (a=3 and b=1),a b a*b,clas=a b,nc=1);
%bench(12,(a=1 and b>2) or (a=4 and b<3),a b a*b,clas=a b,na=4,nb=4,nc=1);
%bench(13,(a=1 and b>2) or (a=2 and b=4) or (a=3 and b=1) or (a=4 and b<3),a b a*b,clas=a b,na=4,nb=4,nc=1);

%bench(21,a*b*c=1,&full);
%bench(22,a*b*c=2 or (a=3 and b=1),&full);
%bench(23,(a=1 and c=2) or (a=3 and c=1),&full);
%bench(24,a eq b,&full);
%bench(25,(a=1 and b=1 and c=2) or (a=3 and b=3 and c=1),&full);
%bench(26,(a=1 and b=3) or (a=3 and b ne 3),&full);

%bench(31,b>a,a b(a),clas=a b);
%bench(32,b>a,a b(a) c a*c b*c(a));
%bench(33,(a=1 and b=3) or (a=3 and b=1),a b a*b,clas=a b);
%bench(34,b>a or c>b,a b(a) c(a b),nc=3);

%bench(41,0,a x a*x,clas=a);
%bench(42,0,a x z a*x a*z,clas=a);
%bench(43,0,a x x*x a*x a*x*x,clas=a);
%bench(44,0,a x x*x x*a x*x*a,clas=a,na=4);
%bench(45,0,a x x*x x*a,clas=a);
%bench(46,0,a x x*x x*x*a,clas=a);
%bench(47,0,a x x*x x*x*a x*a,clas=a);

/* Bit zero removes cell (1,1,1). Last dimension changes fastest. */
%macro mask(id,m);
  %bench(&id,band(&m,2**(6*(a-1)+2*(b-1)+c-1)) ne 0,&full);
%mend;
ods exclude all;
%mask(51,74916); %mask(52,8865); %mask(53,4613); %mask(54,9348);
%mask(55,10266); %mask(56,1408); %mask(57,12037); %mask(58,34329);
ods exclude none;
