/* Correlated adjusted means. SAS OnDemand 9.4 M9 labels these Dunnett-Hsu. */
%put BVER=&sysvlong4;
%macro hs(id,shift,control);
data work.oshs&id;
  do g=1 to 5; do i=1 to 4+g;
    x=i+(&shift); y=g+2*x+mod(7*i+3*g,11); output;
  end; end;
run;
proc mixed data=work.oshs&id;
  class g; model y=g x;
  lsmeans g / diff=control("&control") adjust=dunnett cl;
  ods output Diffs=work.oshd&id;
run;
data _null_; set work.oshd&id;
  put "HS&id " g _g estimate best18. stderr best18. adjp best18. adjlower best18. adjupper best18.;
run;
%mend;
%hs(1,g*g,1); %hs(2,g*g,3); %hs(3,mod(g*7,3),1); %hs(4,g,1);
